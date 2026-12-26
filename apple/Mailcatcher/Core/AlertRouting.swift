import Foundation

enum MailSource: Sendable, Hashable {
    case listener, relay
}

// Never put service URLs, bearer tokens, project names or mail content into
// notification metadata. Resolve the ID against the active pairing on tap.
struct AlertTarget: Sendable, Equatable {
    let messageID: String
    let installationID: UUID
    let source: MailSource

    init(messageID: String, installationID: UUID, source: MailSource) {
        self.messageID = messageID
        self.installationID = installationID
        self.source = source
    }

    init?(userInfo: [AnyHashable: Any], isPush: Bool) {
        guard let id = userInfo["messageId"] as? String, !id.isEmpty, id.utf8.count <= 256,
              id != ".", id != "..", !id.contains("/"), !id.contains("\\"),
              !id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let installation = userInfo["installationId"] as? String,
              let uuid = UUID(uuidString: installation) else { return nil }
        messageID = id
        installationID = uuid
        source = !isPush && userInfo["localListener"] as? Bool == true ? .listener : .relay
    }

    var userInfo: [String: Any] {
        ["messageId": messageID, "installationId": installationID.uuidString, "localListener": source == .listener]
    }

    func resolve(installation: UUID, listener: Client?, relay: Client?,
                 load: @Sendable (Client, String) async throws -> Message = { try await $0.message($1) }) async throws -> (Message, Client) {
        guard installation == installationID, let client = source == .listener ? listener : relay else {
            throw ClientError("This alert belongs to a previous connection.")
        }
        let message = try await load(client, messageID)
        guard message.id == messageID else { throw ClientError("The service returned a different message.") }
        return (message, client)
    }
}

struct MailTap: Identifiable, Equatable, Sendable {
    let id = UUID()
    let target: AlertTarget
}

struct Arrival: Sendable, Equatable {
    let id: String
    let watched: Bool
}

// A source's first successful snapshot is its baseline. Track IDs across both
// sources so edits, retries and an upload of a locally seen capture stay quiet.
struct ArrivalTracker {
    private var baseline = Set<MailSource>()
    private var seen = [String: Date]()
    private var started: Date
    private var reported = [String: String]()
    private(set) var watches = [String: String]()
    private var watchStart = [String: Date]()

    init(now: Date = .now) { started = now }

    mutating func watch(_ message: Message, threshold: String?, now: Date = .now) {
        let key = message.watchKey
        watches[key] = threshold
        watchStart[key] = threshold == nil ? nil : now
        if threshold == nil { reported.removeValue(forKey: key) }
    }

    mutating func resume(now: Date = .now) {
        // Don’t replay mail that arrived while this foreground reader was away.
        started = now
    }

    func isWatchedAlert(_ id: String) -> Bool { reported.values.contains(id) }

    mutating func claimWarning(_ message: Message) -> Bool {
        let key = message.watchKey
        guard reported[key] == nil, let threshold = watches[key],
              let since = watchStart[key], message.capturedAt >= since,
              message.hasErrors || (threshold == "warning" && !message.issues.isEmpty) else { return false }
        reported[key] = message.id
        return true
    }

    mutating func arrivals(in messages: [Message], from source: MailSource,
                           enabled: Bool, pushActive: Bool, now: Date = .now) -> [Arrival] {
        let first = baseline.insert(source).inserted
        let cutoff = max(started, now.addingTimeInterval(-300))
        seen = seen.filter { $0.value >= cutoff }
        var arrivals = [Arrival]()
        for message in messages {
            guard message.capturedAt >= cutoff, seen[message.id] == nil else { continue }
            seen[message.id] = message.capturedAt
            guard !first else { continue }

            let watched = claimWarning(message)
            // APNs owns generic arrivals when available. A locally watched
            // warning takes precedence over the generic foreground banner.
            guard watched || (!pushActive && enabled && !isWatchedAlert(message.id)) else { continue }
            arrivals.append(Arrival(id: message.id, watched: watched))
        }
        return arrivals
    }
}

extension Message {
    var watchKey: String { [project, workstation, run].joined(separator: "\u{0}") }
}
