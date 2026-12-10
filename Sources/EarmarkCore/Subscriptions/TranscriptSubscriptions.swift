import CryptoKit
import Foundation

public struct TranscriptPublication: Codable, Equatable, Sendable {
    public static let didPublish = Notification.Name("com.konayre.earmark.transcript-published")

    public let id: UUID
    /// nil для старой записи, уже имевшей расшифровку до появления подписок.
    public let readyAt: TimeInterval?
    /// Отпечаток пары файлов в последней успешно сохранённой публикации.
    public var revision: String?

    public init(id: UUID = UUID(), readyAt: Date?) {
        self.id = id
        self.readyAt = readyAt?.timeIntervalSince1970
    }

    public static func revision(json: Data, text: Data) -> String {
        var hash = SHA256()
        hash.update(data: Data(SHA256.hash(data: json)))
        hash.update(data: Data(SHA256.hash(data: text)))
        return Data(hash.finalize()).base64EncodedString()
    }
}

public enum TranscriptSeries {
    public static func key(for seriesId: String) -> String? {
        guard let base = seriesId.components(separatedBy: "/RID=").first, !base.isEmpty else { return nil }
        return SHA256.hash(data: Data(base.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public enum TranscriptSubscriptionFilter: Codable, Equatable, Sendable {
    case all
    case recording(id: String)
    case series(key: String)

    func matches(_ event: TranscriptReadyEvent) -> Bool {
        switch self {
        case .all: true
        case .recording(let id): event.recordingId == id
        case .series(let key): event.seriesKey == key
        }
    }
}

public struct TranscriptSubscription: Codable, Equatable, Sendable {
    public let id: UUID
    public let automationId: UUID
    public let filter: TranscriptSubscriptionFilter
    // ISO 8601 в EarmarkJSON теряет доли секунды. Граница подписки нужна без округления.
    public let registeredAt: TimeInterval
}

/// Снимок уже опубликованной и доступной расшифровки. Вызывающий проверяет это до передачи в реестр.
/// ID и время первой готовности приходят из постоянного маркера. Старую запись без маркера можно
/// включить по точному ID: readyAt == nil, а реестр запомнит переданный ID события при постановке.
public struct TranscriptReadyEvent: Sendable {
    public let id: UUID
    public let recordingId: String
    public let seriesKey: String?
    public let readyAt: Date?

    public init(id: UUID, recordingId: String, seriesKey: String? = nil, readyAt: Date?) {
        self.id = id
        self.recordingId = recordingId
        self.seriesKey = seriesKey
        self.readyAt = readyAt
    }
}

public struct TranscriptDelivery: Codable, Equatable, Sendable {
    public let automationId: UUID
    public let eventId: UUID
    public let recordingId: String
}

public struct TranscriptDeliveryClaim: Codable, Equatable, Sendable {
    public let delivery: TranscriptDelivery
    public let id: UUID
}

public enum TranscriptClaimSettlement: String, Encodable, Sendable {
    case published
    case alreadyPublished = "already_published"
    case released
    case unknownClaim = "unknown_claim"

    public var settled: Bool { self != .unknownClaim }
}
