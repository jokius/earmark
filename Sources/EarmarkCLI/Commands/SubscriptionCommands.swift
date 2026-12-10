import EarmarkCore
import Foundation

enum SubscriptionCommands {
    static func add(_ parsed: ParsedCommand, _ context: CLIContext) async throws(EarmarkError) -> JSONValue {
        let automation = try uuid("automation", in: parsed)
        let filters = ["all", "recording", "series", "series-from"].filter { parsed.options[$0] != nil }
        guard filters.count == 1, let selector = filters.first, let value = parsed.options[selector] else {
            throw .invalidArguments("choose exactly one of --all, --recording, --series and --series-from")
        }
        let filter: TranscriptSubscriptionFilter
        switch selector {
        case "all": filter = .all
        case "recording": filter = .recording(id: value)
        case "series": filter = .series(key: value)
        default:
            let recordings = try DiskCommands.recordingStore(context)
            guard let folder = try disk("cannot resolve the recording", { try recordings.find(id: value) }),
                let key = (folder.meta?.event ?? folder.manifest?.event)?.transcriptSeriesKey
            else { throw .notFound("no series key for this recording") }
            filter = .series(key: key)
        }
        let ready: TranscriptReadyEvent?
        if parsed.flag("include-ready") {
            guard case .recording(let id) = filter else {
                throw .invalidArguments("--include-ready requires --recording")
            }
            let readiness = TranscriptReadiness(recordings: try DiskCommands.recordingStore(context))
            guard
                let event = try disk("cannot check the transcript", { try readiness.event(recordingId: id) })
            else {
                throw .notFound("no readable, ready transcript for this recording")
            }
            ready = event
        } else {
            ready = nil
        }
        let subscription = try disk("cannot add subscription") {
            try TranscriptSubscriptionStore().subscribe(
                automationId: automation, filter: filter, includingReady: ready)
        }
        return try encodeJSON(subscription)
    }

    static func list(_ parsed: ParsedCommand, _ context: CLIContext) async throws(EarmarkError) -> JSONValue {
        let automation = try uuid("automation", in: parsed)
        return try encodeJSON(
            disk("cannot read subscriptions") {
                try TranscriptSubscriptionStore().subscriptions(automationId: automation)
            })
    }

    static func remove(_ parsed: ParsedCommand, _ context: CLIContext) async throws(EarmarkError) -> JSONValue
    {
        let automation = try uuid("automation", in: parsed)
        let id = try uuid("id", in: parsed)
        return try [
            "removed": .bool(
                disk("cannot remove subscription") {
                    try TranscriptSubscriptionStore().unsubscribe(id: id, automationId: automation)
                })
        ]
    }

    static func claim(_ parsed: ParsedCommand, _ context: CLIContext) async throws(EarmarkError) -> JSONValue
    {
        let automation = try uuid("automation", in: parsed)
        let readiness = TranscriptReadiness(recordings: try DiskCommands.recordingStore(context))
        let claim = try disk("cannot claim transcript") {
            try readiness.claim(automationId: automation, subscriptions: TranscriptSubscriptionStore())
        }
        guard let claim else { return .null }
        return [
            "claim_id": .string(claim.id.uuidString),
            "event_id": .string(claim.delivery.eventId.uuidString),
            "recording_id": .string(claim.delivery.recordingId),
        ]
    }

    static func readClaim(_ parsed: ParsedCommand, _ context: CLIContext) async throws(EarmarkError)
        -> JSONValue
    {
        let automation = try uuid("automation", in: parsed)
        let id = try uuid("id", in: parsed)
        let readiness = TranscriptReadiness(recordings: try DiskCommands.recordingStore(context))
        let transcript = try disk("cannot read claimed transcript") {
            try readiness.readClaim(automationId: automation, claimId: id, subscriptions: .init())
        }
        return try DiskCommands.renderTranscript(transcript, parsed, context)
    }

    static func claims(_ parsed: ParsedCommand, _ context: CLIContext) async throws(EarmarkError) -> JSONValue
    {
        let automation = try uuid("automation", in: parsed)
        return try encodeJSON(
            disk("cannot read claims") {
                try TranscriptSubscriptionStore().inFlightClaims(automationId: automation)
            })
    }

    static func settle(_ parsed: ParsedCommand, _ context: CLIContext) async throws(EarmarkError) -> JSONValue
    {
        let automation = try uuid("automation", in: parsed)
        let id = try uuid("id", in: parsed)
        let published = parsed.flag("published")
        guard published != parsed.flag("unpublished") else {
            throw .invalidArguments("choose exactly one of --published and --unpublished")
        }
        let result = try disk("cannot settle claim") {
            try TranscriptSubscriptionStore().settle(
                automationId: automation, claimId: id, published: published)
        }
        return ["settled": .bool(result.settled), "status": .string(result.rawValue)]
    }

    static func dispatch(_ parsed: ParsedCommand, _ context: CLIContext) async throws(EarmarkError)
        -> JSONValue
    {
        let recordings = try DiskCommands.recordingStore(context)
        let report: TranscriptHookDispatcher.Report
        do {
            report = try await TranscriptHookDispatcher().dispatch(recordings: recordings)
        } catch let error as EarmarkError {
            throw error
        } catch {
            throw .operationFailed("cannot dispatch transcripts")
        }
        return try encodeJSON(report)
    }

    private static func uuid(_ name: String, in parsed: ParsedCommand) throws(EarmarkError) -> UUID {
        guard let id = UUID(uuidString: try parsed.argument(name)) else {
            throw .invalidArguments("\(name) must be a UUID")
        }
        return id
    }
}
