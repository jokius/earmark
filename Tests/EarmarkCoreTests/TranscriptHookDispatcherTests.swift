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

    private struct Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "earmark-hook-test-\(UUID())", directoryHint: .isDirectory)
        var ledger: URL { directory.appending(path: "ledger.json") }
        var recordings: RecordingStore { RecordingStore(root: directory.appending(path: "recordings")) }

        func write(
            _ id: String, publication: TranscriptPublication?, occurrence: String? = nil,
            readable: Bool = true
        ) throws {
            let folder = recordings.root.appending(path: "Fixture").appending(path: id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let time = Date(timeIntervalSince1970: 1_790_000_000)
            var meta = RecordingMeta(
                id: id, status: .transcribed, trigger: .calendar, title: "Fixture",
                event: occurrence.map { EventRef(id: "fixture", externalId: $0, start: time, end: time) },
                startedAt: time, appVersion: "fixture")
            meta.transcriptPublication = publication
            try recordings.writeMeta(meta, in: folder)
            guard readable else { return }
            let text = Transcript(recordingId: id, model: "fixture", language: "en", segments: [])
            try AtomicFile.write(
                EarmarkJSON.encoder.encode(text), to: folder.appending(path: RecordingFiles.transcript))
            try AtomicFile.write(Data(), to: folder.appending(path: RecordingFiles.transcriptText))
        }
    }
}
