import EarmarkCore
import Foundation
import Testing

@Suite("Локальные подписки на расшифровки")
struct TranscriptSubscriptionStoreTests {
    private let registeredAt = Date(timeIntervalSince1970: 1_790_000_000.5)

    @Test("Подписки переживают перезапуск и выбирают только готовность после регистрации")
    func forwardOnlyAndFilterMatching() throws {
        let url = temporaryStoreURL()
        let store = TranscriptSubscriptionStore(url: url, now: { registeredAt })
        let all = UUID(), exact = UUID(), series = UUID()
        let allRule = try store.subscribe(automationId: all, filter: .all)
        try store.subscribe(automationId: exact, filter: .recording(id: "target"))
        try store.subscribe(automationId: series, filter: .series(key: "series-a"))

        let reopened = TranscriptSubscriptionStore(url: url)
        #expect(try reopened.subscriptions(automationId: all) == [allRule])
        #expect(try reopened.subscribe(automationId: all, filter: .all) == allRule)
        let target = ready("target", secondsAfterSubscription: 0.25)
        let recurring = ready("recurring", seriesKey: "series-a", secondsAfterSubscription: 0.25)
        let otherSeries = ready("other", seriesKey: "series-b", secondsAfterSubscription: 0.25)
        try reopened.reconcile([
            ready("older", seriesKey: "series-a", secondsAfterSubscription: -0.25),
            ready("at-boundary", secondsAfterSubscription: 0),
            TranscriptReadyEvent(id: UUID(), recordingId: "old-without-marker", readyAt: nil),
            target, recurring, otherSeries,
        ])

        let pending = try reopened.pendingDeliveries()
        #expect(pending.count == 5)
        #expect(eventIds(for: all, in: pending) == [target.id, recurring.id, otherSeries.id])
        #expect(eventIds(for: exact, in: pending) == [target.id])
        #expect(eventIds(for: series, in: pending) == [recurring.id])
    }

    @Test("Уже готовая запись включается явно и только по её точному ID")
    func includeReadyRequiresExactId() throws {
        let url = temporaryStoreURL()
        let store = TranscriptSubscriptionStore(url: url, now: { registeredAt })
        let automation = UUID()
        let old = TranscriptReadyEvent(id: UUID(), recordingId: "older", seriesKey: "series-a", readyAt: nil)
        #expect(throws: EarmarkError.self) {
            try store.subscribe(automationId: automation, filter: .all, includingReady: old)
        }
        #expect(throws: EarmarkError.self) {
            try store.subscribe(
                automationId: automation, filter: .series(key: "series-a"), includingReady: old)
        }
        #expect(throws: EarmarkError.self) {
            try store.subscribe(
                automationId: automation, filter: .recording(id: "other"), includingReady: old)
        }
        #expect(try store.subscriptions(automationId: automation).isEmpty)

        let filter = TranscriptSubscriptionFilter.recording(id: "older")
        let rule = try store.subscribe(automationId: automation, filter: filter)
        try store.reconcile([old, ready("older", secondsAfterSubscription: -0.25)])
        #expect(try store.pendingDeliveries().isEmpty)

        #expect(try store.subscribe(automationId: automation, filter: filter, includingReady: old) == rule)
        let reopened = TranscriptSubscriptionStore(url: url)
        let sameRecording = TranscriptReadyEvent(id: UUID(), recordingId: "older", readyAt: nil)
        try reopened.subscribe(automationId: automation, filter: filter, includingReady: sameRecording)
        #expect(try reopened.pendingDeliveries().map(\.eventId) == [old.id])
    }

    @Test("Пересечение правил даёт одну доставку, снятие последнего правила отменяет ожидание")
    func overlappingRulesAndUnsubscribe() throws {
        let url = temporaryStoreURL()
        let store = TranscriptSubscriptionStore(url: url, now: { registeredAt })
        let automation = UUID()
        let all = try store.subscribe(automationId: automation, filter: .all)
        let exact = try store.subscribe(automationId: automation, filter: .recording(id: "example"))
        let series = try store.subscribe(automationId: automation, filter: .series(key: "series-a"))
        let event = ready("example", seriesKey: "series-a")
        let other = ready("other")
        try store.reconcile([event, event, other])
        #expect(try store.pendingDeliveries().map(\.eventId) == [event.id, other.id])

        #expect(try store.unsubscribe(id: all.id, automationId: UUID()) == false)
        #expect(try store.unsubscribe(id: all.id, automationId: automation))
        #expect(try store.pendingDeliveries().map(\.eventId) == [event.id])
        #expect(try store.unsubscribe(id: exact.id, automationId: automation))
        #expect(try store.pendingDeliveries().map(\.eventId) == [event.id])
        #expect(try store.unsubscribe(id: series.id, automationId: automation))

        let reopened = TranscriptSubscriptionStore(url: url)
        try reopened.reconcile([event, other])
        #expect(try reopened.pendingDeliveries().isEmpty)
        #expect(try reopened.subscriptions(automationId: automation).isEmpty)
        #expect(try reopened.claim(automationId: automation, eventId: event.id) == nil)
        #expect(try reopened.unsubscribe(id: series.id, automationId: automation) == false)
    }

    @Test("Повтор запуска, перезапуск и повторный маркер записи не дают второго захвата")
    func durableClaimAndCompletion() throws {
        let url = temporaryStoreURL()
        let store = TranscriptSubscriptionStore(url: url, now: { registeredAt })
        let automation = UUID(), other = UUID()
        try store.subscribe(automationId: automation, filter: .all)
        try store.subscribe(automationId: other, filter: .all)
        let event = ready("example")
        try store.reconcile([event])
        let first = try #require(try store.claim(automationId: automation, eventId: event.id))
        let independent = try #require(try store.claim(automationId: other, eventId: event.id))
        #expect(first.delivery.eventId == independent.delivery.eventId)
        #expect(first.id != independent.id)

        let reopened = TranscriptSubscriptionStore(url: url)
        #expect(try reopened.inFlightClaims(automationId: automation) == [first])
        #expect(try reopened.claim(automationId: automation, eventId: event.id) == nil)
        #expect(try reopened.claim(automationId: automation) == nil)
        #expect(try reopened.complete(first))
        #expect(try reopened.complete(first))
        #expect(try reopened.releaseUnpublished(first) == false)

        let afterCompletion = TranscriptSubscriptionStore(url: url)
        let alias = ready("example")
        try afterCompletion.reconcile([event, alias])
        #expect(try afterCompletion.inFlightClaims(automationId: automation).isEmpty)
        #expect(try afterCompletion.pendingDeliveries().isEmpty)
        #expect(try afterCompletion.claim(automationId: automation, eventId: alias.id) == nil)
    }

    @Test("Сверка может вернуть неподтверждённый захват, устаревший захват недействителен")
    func releaseUnpublished() throws {
        let store = TranscriptSubscriptionStore(url: temporaryStoreURL(), now: { registeredAt })
        let automation = UUID()
        let rule = try store.subscribe(automationId: automation, filter: .all)
        try store.reconcile([ready("example")])
        let first = try #require(try store.claim(automationId: automation))
        #expect(try store.releaseUnpublished(first))
        let second = try #require(try store.claim(automationId: automation))
        #expect(first.delivery == second.delivery)
        #expect(first.id != second.id)
        #expect(try store.complete(first) == false)
        #expect(try store.releaseUnpublished(first) == false)

        #expect(try store.unsubscribe(id: rule.id, automationId: automation))
        #expect(try store.inFlightClaims(automationId: automation) == [second])
        #expect(try store.releaseUnpublished(second))
        #expect(try store.pendingDeliveries().isEmpty)
        #expect(try store.claim(automationId: automation) == nil)
    }

    @Test("Конкурирующие экземпляры реестра выдают только один захват", .timeLimit(.minutes(1)))
    func oneConcurrentClaim() async throws {
        let url = temporaryStoreURL()
        let store = TranscriptSubscriptionStore(url: url, now: { registeredAt })
        let automation = UUID()
        try store.subscribe(automationId: automation, filter: .all)
        let event = ready("example")
        try store.reconcile([event])

        let claims = try await withThrowingTaskGroup(of: TranscriptDeliveryClaim?.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    let contender = TranscriptSubscriptionStore(url: url)
                    let deadline = ContinuousClock.now + .seconds(5)
                    while true {
                        do {
                            return try contender.claim(automationId: automation, eventId: event.id)
                        } catch let error as EarmarkError
                            where error.exitCode == ExitCode.busy.rawValue && ContinuousClock.now < deadline
                        {
                            try await Task.sleep(for: .milliseconds(5))
                        }
                    }
                }
            }
            return try await group.reduce(into: [TranscriptDeliveryClaim]()) { claims, claim in
                if let claim { claims.append(claim) }
            }
        }
        #expect(claims.count == 1)
        #expect(try store.inFlightClaims(automationId: automation) == claims)
    }

    @Test("Повреждённый журнал не сбрасывается, а совпадение ID разных записей отклоняется")
    func conflictingIdentityAndCorruptState() throws {
        let url = temporaryStoreURL()
        let store = TranscriptSubscriptionStore(url: url, now: { registeredAt })
        let automation = UUID()
        try store.subscribe(automationId: automation, filter: .all)
        let event = ready("example")
        try store.reconcile([event])
        let collision = TranscriptReadyEvent(id: event.id, recordingId: "other", readyAt: event.readyAt)
        #expect(throws: EarmarkError.self) { try store.reconcile([collision]) }
        #expect(try store.pendingDeliveries().map(\.recordingId) == [event.recordingId])

        let corrupt = Data("{invalid".utf8)
        try corrupt.write(to: url)
        #expect(throws: EarmarkError.self) { try store.claim(automationId: automation) }
        #expect(try Data(contentsOf: url) == corrupt)
    }

    private func temporaryStoreURL() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "earmark-subscriptions-\(UUID().uuidString)", directoryHint: .isDirectory)
            .appending(path: "subscriptions.json")
    }

    private func ready(
        _ recordingId: String, seriesKey: String? = nil, secondsAfterSubscription: TimeInterval = 1
    ) -> TranscriptReadyEvent {
        TranscriptReadyEvent(
            id: UUID(), recordingId: recordingId, seriesKey: seriesKey,
            readyAt: registeredAt.addingTimeInterval(secondsAfterSubscription))
    }

    private func eventIds(for automation: UUID, in deliveries: [TranscriptDelivery]) -> Set<UUID> {
        Set(deliveries.filter { $0.automationId == automation }.map(\.eventId))
    }
}
