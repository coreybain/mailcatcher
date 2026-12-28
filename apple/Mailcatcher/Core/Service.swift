import Foundation

// Shapes shared with internal/model/next.go. Every field a newer service adds
// is optional here, so this app still reads mail from an older one.

struct Preheader: Codable, Equatable, Sendable {
    let text: String
    let explicit: Bool
}

struct MailAction: Codable, Equatable, Sendable {
    var code: String?
    var link: String?
    var label: String?
    var oneTime: Bool?
}

struct MailChange: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let op: String
    let kinds: [String]
    let title: String
    var before: String?
    var after: String?
    var detail: String?
    var label: String?
    let name: String
    var path: String?
    var beforePath: String?
}

struct ChangeList: Decodable, Equatable, Sendable {
    struct Source: Decodable, Equatable, Sendable {
        let id: String
        var version: Int?
        var capturedAt: Date?
    }
    let since: Source
    let changes: [MailChange]
}

struct MailTemplate: Codable, Equatable, Sendable, Identifiable {
    struct Version: Codable, Equatable, Sendable, Identifiable {
        let number: Int
        var layout: String?
        let messageId: String
        let firstSeen: Date
        let lastSeen: Date
        let captures: Int
        let size: Int
        let warnings: Int
        let plainText: Bool
        var excluded: Bool?
        var id: Int { number }
    }
    let id: String
    let project: String
    let name: String
    let suggested: Bool
    let total: Int
    let versions: [Version]

    /// Newest first, without the ones someone removed.
    var history: [Version] { versions.filter { $0.excluded != true }.sorted { $0.number > $1.number } }
}

struct JourneyStep: Codable, Equatable, Sendable, Identifiable {
    var title: String
    var template: String
    /// Zero means any number.
    var times = 1
    var within = 30
    var id: String { title + "\n" + template }
}

struct Journey: Codable, Equatable, Sendable {
    var name: String
    var project: String
    var order: Int
    var steps: [JourneyStep]
}

struct IgnoredChanges: Codable, Equatable, Sendable { var ids: [String] }
struct EnvironmentFix: Codable, Equatable, Sendable { var environment: String }

struct Library: Codable, Equatable, Sendable {
    struct Items: Codable, Equatable, Sendable {
        var journeys: [String: Journey]?
        var ignored: [String: IgnoredChanges]?
        var environments: [String: [String: String]]?
    }
    var revision: String
    var items: Items
    static let empty = Library(revision: "", items: Items())
}

struct FleetCommand: Codable, Equatable, Sendable, Identifiable {
    struct Step: Codable, Equatable, Sendable, Identifiable {
        let name: String
        let state: String
        var detail: String?
        var hours: Int?
        var frees: Int?
        var id: String { name }
    }
    let id: String
    let workstation: String
    let kind: String
    let state: String
    var percent: Int?
    var from: String?
    var to: String?
    var detail: String?
    var steps: [Step]?

    var finished: Bool { ["done", "restored", "failed"].contains(state) }
}

struct Simulation: Codable, Equatable, Sendable, Identifiable {
    struct Event: Codable, Equatable, Sendable {
        let at: Date
        let text: String
        let kind: String
    }
    let id: String
    let scenario: String
    let smtpHost: String
    let smtpPort: Int
    let left: Int
    let finished: Bool
    let expiresAt: Date
    let log: [Event]?
}

struct FixRequest: Codable, Equatable, Sendable, Identifiable {
    struct Email: Codable, Equatable, Sendable {
        var messageId: String
        var project = ""
        var subject = ""
        var from = ""
        var to = ""
        var capturedAt: Date?
        var workstation = ""
        var environment: String?
        var run: String?
        var runName: String?
        var runNumber: Int?
        var template: String?
        var version: Int?
        var tags: [String]?
        var links: [String]?
        var findings: [Finding]?
        var changes: [MailChange]?
    }
    struct View: Codable, Equatable, Sendable {
        var width: Int
        var look: String
        var images: Bool
        var zoom: Int
    }
    struct Selection: Codable, Equatable, Sendable {
        var kind: String
        var path: String?
        var selector: String?
        var text: String?
        var html: String?
        var styles: [String: String]?
        var within: [String]?
        var x = 0.0
        var y = 0.0
        var width = 0.0
        var height = 0.0
    }
    var id = ""
    var createdAt: Date?
    var updatedAt: Date?
    var status = "open"
    var comment: String
    var reply: String?
    var sent: String?
    var thread: String?
    var email: Email
    var view: View
    var selection: Selection
    var picture: Data?
}

extension ServiceStatus {
    func supports(_ feature: String) -> Bool { features?.contains(feature) == true }
}

extension Client {
    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, target in
            var value = target.singleValueContainer()
            try value.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
        return encoder
    }

    func changes(_ id: String, since source: String) async throws -> ChangeList {
        try await request(["messages", id, "changes"], query: [URLQueryItem(name: "since", value: source)])
    }

    func templates() async throws -> [MailTemplate] {
        struct List: Decodable { let templates: [MailTemplate]? }
        let list: List = try await request(["templates"])
        return list.templates ?? []
    }

    func templateVersion(_ id: String, _ number: Int) async throws -> Message {
        try await request(["templates", id, "versions", String(number)])
    }

    enum TemplateEdit: Encodable {
        case name(String), exclude(Int), include(Int)
        func encode(to encoder: Encoder) throws {
            enum Keys: String, CodingKey { case name, exclude, include }
            var body = encoder.container(keyedBy: Keys.self)
            switch self {
            case .name(let value): try body.encode(value, forKey: .name)
            case .exclude(let value): try body.encode(value, forKey: .exclude)
            case .include(let value): try body.encode(value, forKey: .include)
            }
        }
    }

    func editTemplate(_ id: String, _ edit: TemplateEdit) async throws {
        let _: Ignored = try await request(["templates", id], "PUT", body: JSONEncoder().encode(edit))
    }

    func library() async throws -> Library { try await request(["library"]) }

    /// Saves one shared setting. Nil deletes it. A change someone else made
    /// since `previous` fails instead of being overwritten.
    func saveLibrary<Value: Encodable & Sendable>(_ kind: String, _ key: String, _ value: Value?, previous: Value?) async throws {
        let _: Ignored = try await request(["library", kind, key], "PUT", body: JSONEncoder().encode(LibraryEdit(value: value, previous: previous)))
    }

    func command(_ workstation: String, kind: String, hours: Int? = nil) async throws -> FleetCommand {
        struct Order: Encodable { let kind: String; let hours: Int? }
        return try await request(["workstations", workstation, "commands"], "POST", body: JSONEncoder().encode(Order(kind: kind, hours: hours)))
    }

    func commandProgress(_ command: FleetCommand) async throws -> FleetCommand {
        try await request(["workstations", command.workstation, "commands", command.id])
    }

    func simulate(_ scenario: String, count: Int = 3, seconds: Int = 10, recipient: String = "") async throws -> Simulation {
        struct Start: Encodable { let scenario: String; let count: Int; let seconds: Int; let recipient: String }
        return try await request(["simulations"], "POST", body: JSONEncoder().encode(Start(scenario: scenario, count: count, seconds: seconds, recipient: recipient)))
    }

    func simulation(_ id: String) async throws -> Simulation { try await request(["simulations", id]) }

    func endSimulation(_ id: String) async throws {
        let _: Ignored = try await request(["simulations", id], "DELETE")
    }

    func fixes() async throws -> [FixRequest] {
        struct List: Decodable { let fixes: [FixRequest]? }
        let list: List = try await request(["fixes"])
        return list.fixes ?? []
    }

    func saveFix(_ fix: FixRequest) async throws -> FixRequest {
        try await request(["fixes"], "POST", body: Self.encoder().encode(fix))
    }

    func updateFix(_ id: String, status: String? = nil, sent: String? = nil, thread: String? = nil) async throws -> FixRequest {
        struct Edit: Encodable { let status: String?; let sent: String?; let thread: String? }
        return try await request(["fixes", id], "PATCH", body: JSONEncoder().encode(Edit(status: status, sent: sent, thread: thread)))
    }

    func deleteFix(_ id: String) async throws {
        let _: Ignored = try await request(["fixes", id], "DELETE")
    }

    /// A token that can only read fix requests and the emails they point to.
    func agentAccess(name: String) async throws -> String {
        struct Grant: Decodable { let token: String }
        let grant: Grant = try await request(["fixes", "access"], "POST", body: JSONEncoder().encode(["name": name]))
        return grant.token
    }

    /// Accepts any JSON body, or none, when only success matters.
    struct Ignored: Decodable, Sendable { init(from decoder: Decoder) throws {} ; init() {} }
}

private struct LibraryEdit<Value: Encodable>: Encodable {
    let value: Value?
    let previous: Value?
    private enum CodingKeys: String, CodingKey { case value, previous }
    func encode(to encoder: Encoder) throws {
        var body = encoder.container(keyedBy: CodingKeys.self)
        try body.encode(value, forKey: .value)
        try body.encodeIfPresent(previous, forKey: .previous)
    }
}
