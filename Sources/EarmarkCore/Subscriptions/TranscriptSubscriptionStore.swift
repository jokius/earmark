import Foundation

/// Локальный реестр и очередь. Все процессы записывают их одним read-modify-write под flock.
public struct TranscriptSubscriptionStore: Sendable {
    private let url: URL
    private let now: @Sendable () -> Date

    public init(
        url: URL = EarmarkPaths.supportDir.appending(path: "transcript-subscriptions.json"),
        now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.url = url
        self.now = now
    }

    public func subscriptions(automationId: UUID) throws -> [TranscriptSubscription] {
        try load().subscriptions.filter { $0.automationId == automationId }
    }

    func hasSubscriptions() throws -> Bool { try !load().subscriptions.isEmpty }

    /// Исторические, уже обработанные и не совпадающие записи можно отсеять по одной meta.json.
    func unreconciledIds(for events: [TranscriptReadyEvent]) throws -> Set<String> {
        let state = try load()
        return Set(
            events.filter { event in
                state.matching(event).contains { subscription in
                    guard let entry = state.deliveries[subscription.automationId]?[event.recordingId]
                    else { return true }
                    if case .completed = entry.state { return false }
                    return !entry.subscriptionIds.contains(subscription.id)
                }
            }.map(\.recordingId))
    }

    /// Резервирует окно запуска на автоматизацию. Ответ Orca не подтверждает обработку, поэтому
    /// задание остаётся ожидающим до захвата агентом, даже при exit 0.
    func reserveWake(for delivery: TranscriptDelivery, retryAfter: TimeInterval) throws -> Bool {
        try update { state in
            let time = now().timeIntervalSince1970
            let automation = delivery.automationId
            guard let entry = state.deliveries[automation]?[delivery.recordingId],
                entry.delivery == delivery, entry.state == .pending,
                state.wakeNotBefore?[automation].map({ $0 <= time }) ?? true
            else { return false }
            var windows = state.wakeNotBefore ?? [:]
            windows[automation] = time + retryAfter
            state.wakeNotBefore = windows
            return true
        }
    }

    /// Повтор той же подписки сохраняет её ID и границу готовности. История включается одним точным ID.
    @discardableResult
    public func subscribe(
        automationId: UUID, filter: TranscriptSubscriptionFilter,
        includingReady event: TranscriptReadyEvent? = nil
    ) throws -> TranscriptSubscription {
        switch filter {
        case .recording(let id) where id.isEmpty, .series(let id) where id.isEmpty:
            throw EarmarkError.invalidArguments("subscription selector is empty")
        default:
            break
        }
        if let event, filter != .recording(id: event.recordingId) {
            throw EarmarkError.invalidArguments("an already ready transcript requires its exact recording id")
        }
        return try update { state in
            let subscription: TranscriptSubscription
            if let existing = state.subscriptions.first(where: {
                $0.automationId == automationId && $0.filter == filter
            }) {
                subscription = existing
            } else {
                subscription = TranscriptSubscription(
                    id: UUID(), automationId: automationId, filter: filter,
                    registeredAt: now().timeIntervalSince1970)
                state.subscriptions.append(subscription)
            }
            if let event {
                try state.enqueue(event, automationId: automationId, subscriptionIds: [subscription.id])
            }
            return subscription
        }
    }

    /// Снимает только своё правило. Уже выданный захват сохраняется до подтверждения или сверки.
    @discardableResult
    public func unsubscribe(id: UUID, automationId: UUID) throws -> Bool {
        try update { state in
            guard
                let index = state.subscriptions.firstIndex(where: {
                    $0.id == id && $0.automationId == automationId
                })
            else { return false }
            state.subscriptions.remove(at: index)
            if let deliveries = state.deliveries[automationId] {
                state.deliveries[automationId] = deliveries.compactMapValues { entry in
                    var entry = entry
                    entry.subscriptionIds.remove(id)
                    return entry.state == .pending && entry.subscriptionIds.isEmpty ? nil : entry
                }
            }
            return true
        }
    }

    /// Повторный обход после перезапуска безопасен. Граница сравнивается со временем публикации,
    /// а не со временем, когда диспетчер впервые увидел запись.
    public func reconcile(_ events: [TranscriptReadyEvent]) throws {
        try update { state in
            for event in events {
                let matching = state.matching(event)
                for (automationId, subscriptions) in Dictionary(grouping: matching, by: \.automationId) {
                    try state.enqueue(
                        event, automationId: automationId, subscriptionIds: Set(subscriptions.map(\.id)))
                }
            }
        }
    }

    /// Снимок для запуска Orca. Задание выдаёт только claim внутри запущенного агента.
    public func pendingDeliveries() throws -> [TranscriptDelivery] {
        try load().deliveries.values.flatMap { entries in
            entries.values.filter { $0.state == .pending }.map(\.delivery)
        }.sorted {
            ($0.automationId.uuidString, $0.recordingId) < ($1.automationId.uuidString, $1.recordingId)
        }
    }

    /// Без eventId берёт следующую запись для этой автоматизации. Захват сохраняется до выдачи.
    /// Повторный запуск и перезапуск процесса не дают второй захват того же события.
    public func claim(automationId: UUID, eventId: UUID? = nil, revision: String? = nil) throws
        -> TranscriptDeliveryClaim?
    {
        try update { state in
            guard
                let entry = state.deliveries[automationId]?.values.filter({
                    $0.state == .pending && (eventId == nil || $0.delivery.eventId == eventId)
                }).min(by: { $0.delivery.recordingId < $1.delivery.recordingId })
            else { return nil }
            let claim = TranscriptDeliveryClaim(delivery: entry.delivery, id: UUID())
            state.deliveries[automationId]?[entry.delivery.recordingId]?.state = .claimed(id: claim.id)
            state.deliveries[automationId]?[entry.delivery.recordingId]?.claimRevision = revision
            return claim
        }
    }

    func verifyClaim(_ claim: TranscriptDeliveryClaim, revision: String) throws {
        try update { state in
            let delivery = claim.delivery
            guard let entry = state.deliveries[delivery.automationId]?[delivery.recordingId],
                entry.delivery == delivery, entry.state == .claimed(id: claim.id)
            else { throw EarmarkError.notFound("no active claim for this automation") }
            guard entry.claimRevision == revision else {
                throw EarmarkError(
                    code: "publication_changed",
                    message:
                        "the claim belongs to a different transcript revision; reconcile before reclaiming",
                    exitCode: .badData)
            }
        }
    }

    /// Снимок для сверки с Orca после прерванного запуска. Право обработать событие выдаёт claim.
    public func inFlightClaims(automationId: UUID) throws -> [TranscriptDeliveryClaim] {
        guard let entries = try load().deliveries[automationId] else { return [] }
        return entries.values.compactMap { entry in
            guard case .claimed(let id) = entry.state else { return nil }
            return TranscriptDeliveryClaim(delivery: entry.delivery, id: id)
        }.sorted { $0.delivery.recordingId < $1.delivery.recordingId }
    }

    /// Подтверждает публикацию результата. Повтор подтверждения тем же захватом — успешный no-op.
    @discardableResult
    public func complete(_ claim: TranscriptDeliveryClaim) throws -> Bool {
        try settle(
            automationId: claim.delivery.automationId, claimId: claim.id,
            published: true, delivery: claim.delivery
        ).settled
    }

    /// Для сверки после завершения прерванного запуска: вызывающий должен подтвердить, что результат
    /// не был опубликован и этот запуск уже не может его опубликовать. По таймеру захват не снимается.
    @discardableResult
    public func releaseUnpublished(_ claim: TranscriptDeliveryClaim) throws -> Bool {
        try settle(
            automationId: claim.delivery.automationId, claimId: claim.id,
            published: false, delivery: claim.delivery
        ).settled
    }

    public func settle(automationId: UUID, claimId: UUID, published: Bool) throws -> TranscriptClaimSettlement
    {
        try settle(automationId: automationId, claimId: claimId, published: published, delivery: nil)
    }

    private func settle(
        automationId: UUID, claimId: UUID, published: Bool, delivery: TranscriptDelivery?
    ) throws -> TranscriptClaimSettlement {
        try update { state in
            guard
                var entry = state.deliveries[automationId]?.values.first(where: {
                    (delivery == nil || $0.delivery == delivery)
                        && ($0.state == .claimed(id: claimId) || $0.state == .completed(id: claimId))
                })
            else { return .unknownClaim }
            if entry.state == .completed(id: claimId) {
                return published ? .alreadyPublished : .unknownClaim
            }
            if published { entry.subscriptionIds.removeAll() }
            entry.claimRevision = nil
            entry.state = published ? .completed(id: claimId) : .pending
            state.deliveries[automationId]?[entry.delivery.recordingId] =
                !published && entry.subscriptionIds.isEmpty ? nil : entry
            return published ? .published : .released
        }
    }

    private func load() throws -> State {
        do {
            return try EarmarkJSON.decoder.decode(State.self, from: Data(contentsOf: url))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return State()
        } catch is DecodingError {
            // Сброс реестра уничтожил бы журнал выданных захватов и разрешил повторы.
            throw EarmarkError.badData("transcript subscription store is corrupt")
        }
    }

    private func update<Result>(_ change: (inout State) throws -> Result) throws -> Result {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        guard let lock = try FileLock.tryAcquire(at: url.appendingPathExtension("lock")) else {
            throw EarmarkError.busy("transcript subscription store is busy; try again")
        }
        defer { lock.release() }
        let before = try load()
        var state = before
        let result = try change(&state)
        if state != before {
            try AtomicFile.write(EarmarkJSON.encoder.encode(state), to: url)
        }
        return result
    }
}

private struct State: Codable, Equatable {
    var subscriptions: [TranscriptSubscription] = []
    // Ключи — UUID автоматизации и ID записи. Запись остаётся единственной и при смене маркера.
    var deliveries: [UUID: [String: DeliveryEntry]] = [:]
    var wakeNotBefore: [UUID: TimeInterval]?

    func matching(_ event: TranscriptReadyEvent) -> [TranscriptSubscription] {
        guard let readyAt = event.readyAt?.timeIntervalSince1970 else { return [] }
        return subscriptions.filter { readyAt > $0.registeredAt && $0.filter.matches(event) }
    }

    mutating func enqueue(_ event: TranscriptReadyEvent, automationId: UUID, subscriptionIds: Set<UUID>)
        throws
    {
        if let entry = deliveries[automationId]?[event.recordingId] {
            if case .completed = entry.state { return }
            deliveries[automationId]?[event.recordingId]?.subscriptionIds.formUnion(subscriptionIds)
            return
        }
        guard deliveries[automationId]?.values.contains(where: { $0.delivery.eventId == event.id }) != true
        else {
            throw EarmarkError.badData("transcript event id belongs to a different recording")
        }
        let delivery = TranscriptDelivery(
            automationId: automationId, eventId: event.id, recordingId: event.recordingId)
        deliveries[automationId, default: [:]][event.recordingId] = DeliveryEntry(
            delivery: delivery, subscriptionIds: subscriptionIds)
    }
}

private struct DeliveryEntry: Codable, Equatable {
    let delivery: TranscriptDelivery
    var subscriptionIds: Set<UUID>
    var state: DeliveryState = .pending
    var claimRevision: String?
}

private enum DeliveryState: Codable, Equatable {
    case pending
    case claimed(id: UUID)
    case completed(id: UUID)
}
