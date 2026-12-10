import Foundation

/// Единственный источник готовности для подписок и выдачи задания агенту.
public struct TranscriptReadiness: Sendable {
    public let recordings: RecordingStore

    public init(recordings: RecordingStore) { self.recordings = recordings }

    public func event(recordingId: String) throws -> TranscriptReadyEvent? {
        guard let folder = try recordings.find(id: recordingId) else { return nil }
        return try withReady(folder) { $0.event }
    }

    public func claim(automationId: UUID, subscriptions: TranscriptSubscriptionStore) throws
        -> TranscriptDeliveryClaim?
    {
        for delivery in try subscriptions.pendingDeliveries() where delivery.automationId == automationId {
            guard let folder = try recordings.find(id: delivery.recordingId) else { continue }
            if let claim = try withReady(
                folder,
                { publication -> TranscriptDeliveryClaim? in
                    guard publication.event.readyAt == nil || publication.event.id == delivery.eventId
                    else { return nil }
                    return try subscriptions.claim(
                        automationId: automationId, eventId: delivery.eventId, revision: publication.revision)
                })
            {
                return claim
            }
        }
        return nil
    }

    public func readClaim(automationId: UUID, claimId: UUID, subscriptions: TranscriptSubscriptionStore)
        throws -> Transcript
    {
        guard
            let claim = try subscriptions.inFlightClaims(automationId: automationId)
                .first(where: { $0.id == claimId })
        else { throw EarmarkError.notFound("no active claim for this automation") }
        guard let folder = try recordings.find(id: claim.delivery.recordingId),
            let transcript = try withReady(
                folder,
                { publication in
                    try subscriptions.verifyClaim(claim, revision: publication.revision)
                    return publication.transcript
                })
        else { throw EarmarkError.busy("claimed transcript is not ready; retry the same claim") }
        return transcript
    }

    private struct ReadyPublication {
        let event: TranscriptReadyEvent
        let revision: String
        let transcript: Transcript
    }

    /// Читаем под тем же lock, что публикация, склейка и перенос. Пустая расшифровка допустима.
    private func withReady<Result>(
        _ folder: RecordingFolder, _ body: (ReadyPublication) throws -> Result?
    ) throws -> Result? {
        guard folder.status == .transcribed,
            let lock = try? FileLock.tryAcquire(at: folder.url.appending(path: RecordingFiles.transcribeLock))
        else { return nil }
        defer { lock.release() }
        guard let meta = try? recordings.readMeta(in: folder.url), meta.status == .transcribed,
            meta.id == folder.id,
            (try? recordings.readManifest(in: folder.url) == nil) == true,
            let data = try? Data(contentsOf: folder.url.appending(path: RecordingFiles.transcript)),
            let transcript = try? EarmarkJSON.decoder.decode(Transcript.self, from: data),
            transcript.recordingId == meta.id,
            let text = try? Data(contentsOf: folder.url.appending(path: RecordingFiles.transcriptText)),
            String(data: text, encoding: .utf8) != nil
        else { return nil }
        let revision = TranscriptPublication.revision(json: data, text: text)
        if let committed = meta.transcriptPublication?.revision, committed != revision { return nil }
        let publicationID = meta.transcriptPublication?.id.uuidString ?? "legacy"
        return try body(
            ReadyPublication(
                event: Self.event(from: meta), revision: "\(publicationID):\(revision)",
                transcript: transcript))
    }

    private static func event(from meta: RecordingMeta) -> TranscriptReadyEvent {
        TranscriptReadyEvent(
            id: meta.transcriptPublication?.id ?? UUID(), recordingId: meta.id,
            seriesKey: meta.event?.transcriptSeriesKey,
            readyAt: meta.transcriptPublication?.readyAt.map(Date.init(timeIntervalSince1970:)))
    }

    func availableEvents(subscriptions: TranscriptSubscriptionStore) throws -> [TranscriptReadyEvent] {
        guard FileManager.default.fileExists(atPath: recordings.root.path) else { return [] }
        let folders = try recordings.list(RecordingFilter(status: .transcribed))
        let markers = folders.compactMap(\.meta).filter { $0.transcriptPublication?.readyAt != nil }.map(
            Self.event)
        let newIds = try subscriptions.unreconciledIds(for: markers)
        let pending = Set(try subscriptions.pendingDeliveries().map(\.recordingId))
        let needed = newIds.union(pending)
        return try folders.compactMap { folder in
            guard let id = folder.id, needed.contains(id) else { return nil }
            return try withReady(folder) { $0.event }
        }
    }
}

/// Безопасно повторяет локальный wake. Orca может запустить несколько чатов, но право на обработку
/// выдаёт только атомарный claim внутри потребителя.
public struct TranscriptHookDispatcher: Sendable {
    private let subscriptions: TranscriptSubscriptionStore
    private let launch: @Sendable (UUID) async -> Bool

    public struct Report: Encodable, Sendable {
        public var accepted = 0
        public var failed = 0
    }

    public init(subscriptions: TranscriptSubscriptionStore = .init()) {
        self.init(subscriptions: subscriptions, launch: Self.runOrca)
    }

    init(subscriptions: TranscriptSubscriptionStore, launch: @escaping @Sendable (UUID) async -> Bool) {
        self.subscriptions = subscriptions
        self.launch = launch
    }

    public func dispatch(recordings: RecordingStore) async throws -> Report {
        var report = Report()
        guard try subscriptions.hasSubscriptions() else { return report }
        let events = try TranscriptReadiness(recordings: recordings).availableEvents(
            subscriptions: subscriptions)
        try subscriptions.reconcile(events)
        let readable = Set(events.map(\.recordingId))
        for delivery in try subscriptions.pendingDeliveries() where readable.contains(delivery.recordingId) {
            try Task.checkCancellation()
            guard try subscriptions.reserveWake(for: delivery, retryAfter: 60) else { continue }
            if await launch(delivery.automationId) { report.accepted += 1 } else { report.failed += 1 }
        }
        return report
    }

    private static func runOrca(automationId: UUID) async -> Bool {
        let paths = ["/Applications/Orca.app/Contents/Resources/bin/orca", "/usr/local/bin/orca"]
        guard let path = paths.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            return false
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = [
            "automations", "run", automationId.uuidString.lowercased(), "--environment", "local", "--json",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return await withCheckedContinuation { continuation in
            process.terminationHandler = { child in
                continuation.resume(
                    returning: child.terminationReason == .exit && child.terminationStatus == 0)
            }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(returning: false)
                return
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 20) {
                if process.isRunning { process.terminate() }
            }
        }
    }
}
