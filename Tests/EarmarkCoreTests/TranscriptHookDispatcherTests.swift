import Foundation
import Synchronization
import Testing

@testable import EarmarkCore

@Suite("Публикация расшифровки и локальный запуск Orca")
struct TranscriptHookDispatcherTests {
    @Test("Полный локальный цикл: фильтры, нечитаемый результат, retry, захват, перезапуск и отмена")
    func dispatchAndClaim() async throws {
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        let clock = Mutex(start)
        let fixture = Fixture()
        let ledger = TranscriptSubscriptionStore(url: fixture.ledger, now: { clock.withLock { $0 } })
        let all = UUID(), exact = UUID(), series = UUID()
        let allRule = try ledger.subscribe(automationId: all, filter: .all)
        try ledger.subscribe(automationId: exact, filter: .recording(id: "old"))
        let seriesKey = try #require(TranscriptSeries.key(for: "synthetic-series/RID=first"))
        let seriesRule = try ledger.subscribe(automationId: series, filter: .series(key: seriesKey))
        let ready = TranscriptPublication(readyAt: start.addingTimeInterval(1))
        try fixture.write("old", publication: nil)
        try fixture.write("one", publication: ready, occurrence: "synthetic-series/RID=first")
        try fixture.write(
            "two", publication: TranscriptPublication(readyAt: start.addingTimeInterval(1)),
            occurrence: "synthetic-series/RID=second")
        try fixture.write("unavailable", publication: TranscriptPublication(readyAt: start), readable: false)
        try fixture.write(
            "unreadable-new", publication: TranscriptPublication(readyAt: start.addingTimeInterval(1)),
            readable: false)

        let launched = Mutex<[UUID]>([])
        let failed = try await TranscriptHookDispatcher(subscriptions: ledger) { automation in
            launched.withLock { $0.append(automation) }
            return false
        }.dispatch(recordings: fixture.recordings)
        #expect(failed.failed == 2)
        #expect(Set(launched.withLock { $0 }) == [all, series])
        #expect(try ledger.pendingDeliveries().map(\.recordingId).sorted() == ["one", "one", "two", "two"])

        let reopened = TranscriptSubscriptionStore(url: fixture.ledger, now: { clock.withLock { $0 } })
        let retry = TranscriptHookDispatcher(subscriptions: reopened) { automation in
            launched.withLock { $0.append(automation) }
            return true
        }
        let throttled = try await retry.dispatch(recordings: fixture.recordings)
        #expect(throttled.accepted == 0)
        clock.withLock { $0 = start.addingTimeInterval(61) }
        let accepted = try await retry.dispatch(recordings: fixture.recordings)
        #expect(accepted.accepted == 2)

        let reader = TranscriptReadiness(recordings: fixture.recordings)
        let first = try #require(try reader.claim(automationId: series, subscriptions: reopened))
        let second = try #require(try reader.claim(automationId: series, subscriptions: reopened))
        #expect(first.delivery.eventId == ready.id)
        #expect(second.delivery.recordingId == "two")
        #expect(try reopened.complete(first))
        #expect(try reader.claim(automationId: series, subscriptions: reopened) == nil)
        #expect(try reopened.inFlightClaims(automationId: series) == [second])

        let old = try #require(try reader.event(recordingId: "old"))
        try reopened.subscribe(automationId: exact, filter: .recording(id: "old"), includingReady: old)
        #expect(try reader.claim(automationId: exact, subscriptions: reopened)?.delivery.eventId == old.id)
        #expect(try reopened.unsubscribe(id: allRule.id, automationId: all))
        #expect(try reopened.unsubscribe(id: seriesRule.id, automationId: series))
        clock.withLock { $0 = start.addingTimeInterval(122) }
        let cancelled = try await retry.dispatch(recordings: fixture.recordings)
        #expect(cancelled.accepted == 0)
        #expect(try reopened.pendingDeliveries().isEmpty)
    }

    @Test("Чтение защищено захватом, блокировкой и версией публикации")
    func readClaim() async throws {
        let fixture = Fixture()
        let recordingId = "one"
        let automation = UUID()
        let publication = TranscriptPublication(readyAt: nil)
        try fixture.write(recordingId, publication: publication)
        let ledger = TranscriptSubscriptionStore(url: fixture.ledger)
        let reader = TranscriptReadiness(recordings: fixture.recordings)
        let event = try #require(try reader.event(recordingId: recordingId))
        try ledger.subscribe(
            automationId: automation, filter: .recording(id: recordingId), includingReady: event)
        let folder = try #require(try fixture.recordings.find(id: recordingId))
        let lock = try #require(
            try FileLock.tryAcquire(at: folder.url.appending(path: RecordingFiles.transcribeLock)))
        #expect(try reader.claim(automationId: automation, subscriptions: ledger) == nil)
        lock.release()

        let claim = try #require(try reader.claim(automationId: automation, subscriptions: ledger))
        let reopened = TranscriptSubscriptionStore(url: fixture.ledger)
        func read(_ owner: UUID? = nil, id: UUID? = nil) throws -> Transcript {
            try reader.readClaim(
                automationId: owner ?? automation, claimId: id ?? claim.id, subscriptions: reopened)
        }
        #expect(try read().recordingId == recordingId)
        #expect(throws: EarmarkError.self) { try read(UUID()) }

        let redo = try #require(
            try FileLock.tryAcquire(at: folder.url.appending(path: RecordingFiles.transcribeLock)))
        #expect(throws: EarmarkError.busy("claimed transcript is not ready; retry the same claim")) {
            try read()
        }
        redo.release()
        try fixture.recordings.updateMeta(in: folder.url) { $0.status = .transcriptionFailed }
        #expect(throws: EarmarkError.busy("claimed transcript is not ready; retry the same claim")) {
            try read()
        }
        #expect(try reopened.inFlightClaims(automationId: automation) == [claim])
        try fixture.recordings.updateMeta(in: folder.url) { $0.status = .transcribed }
        #expect(try read().recordingId == recordingId)

        let text = folder.url.appending(path: RecordingFiles.transcriptText)
        try AtomicFile.write(Data("uncommitted fixture".utf8), to: text)
        #expect(throws: EarmarkError.busy("claimed transcript is not ready; retry the same claim")) {
            try read()
        }
        try fixture.write(recordingId, publication: publication, text: "new synthetic revision")
        do {
            _ = try read()
            Issue.record("a newer publication was returned under an old claim")
        } catch let error as EarmarkError {
            #expect(error.code == "publication_changed")
        }

        #expect(
            try reopened.settle(automationId: automation, claimId: claim.id, published: false) == .released)
        let fresh = try #require(try reader.claim(automationId: automation, subscriptions: reopened))
        #expect(fresh.delivery.eventId == claim.delivery.eventId)
        #expect(try read(id: fresh.id).recordingId == recordingId)
        #expect(
            try reopened.settle(automationId: automation, claimId: claim.id, published: true) == .unknownClaim
        )
        #expect(
            try reopened.settle(automationId: UUID(), claimId: fresh.id, published: true) == .unknownClaim)
        #expect(
            try reopened.settle(automationId: automation, claimId: fresh.id, published: true) == .published)
        #expect(
            try ledger.settle(automationId: automation, claimId: fresh.id, published: true)
                == .alreadyPublished)
        #expect(throws: EarmarkError.self) { try read(id: fresh.id) }
        #expect(try reader.claim(automationId: automation, subscriptions: ledger) == nil)
    }

    private struct Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "earmark-hook-test-\(UUID())", directoryHint: .isDirectory)
        var ledger: URL { directory.appending(path: "ledger.json") }
        var recordings: RecordingStore { RecordingStore(root: directory.appending(path: "recordings")) }

        func write(
            _ id: String, publication: TranscriptPublication?, occurrence: String? = nil,
            readable: Bool = true, text: String = ""
        ) throws {
            let folder = recordings.root.appending(path: "Fixture").appending(path: id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let time = Date(timeIntervalSince1970: 1_790_000_000)
            var meta = RecordingMeta(
                id: id, status: .transcribed, trigger: .calendar, title: "Fixture",
                event: occurrence.map { EventRef(id: "fixture", externalId: $0, start: time, end: time) },
                startedAt: time, appVersion: "fixture")
            meta.transcriptPublication = publication
            if readable {
                let transcript = Transcript(recordingId: id, model: "fixture", language: "en", segments: [])
                let json = try EarmarkJSON.encoder.encode(transcript)
                let textData = Data(text.utf8)
                try AtomicFile.write(json, to: folder.appending(path: RecordingFiles.transcript))
                try AtomicFile.write(textData, to: folder.appending(path: RecordingFiles.transcriptText))
                meta.transcriptPublication?.revision = TranscriptPublication.revision(
                    json: json, text: textData)
            }
            try recordings.writeMeta(meta, in: folder)
        }
    }
}
