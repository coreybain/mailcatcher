import Foundation
import Observation

struct ProjectOptions: Codable, Sendable, Equatable {
    var displayName = ""
    var icon = ""
    var color = ""
    var logo: Data?
    var domains: [String] = []
    var recipients: [String] = []
    var keywords: [String] = []
    var autoTags: [String] = []
    var environment = ""
    var expectedSender = ""
    var expectedLinkHost = ""
    var retentionHours = 0
    var smtpPort = 0
    var archived = false

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        displayName = try values.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        icon = try values.decodeIfPresent(String.self, forKey: .icon) ?? ""
        color = try values.decodeIfPresent(String.self, forKey: .color) ?? ""
        logo = try values.decodeIfPresent(Data.self, forKey: .logo)
        domains = try values.decodeIfPresent([String].self, forKey: .domains) ?? []
        recipients = try values.decodeIfPresent([String].self, forKey: .recipients) ?? []
        keywords = try values.decodeIfPresent([String].self, forKey: .keywords) ?? []
        autoTags = try values.decodeIfPresent([String].self, forKey: .autoTags) ?? []
        environment = try values.decodeIfPresent(String.self, forKey: .environment) ?? ""
        expectedSender = try values.decodeIfPresent(String.self, forKey: .expectedSender) ?? ""
        expectedLinkHost = try values.decodeIfPresent(String.self, forKey: .expectedLinkHost) ?? ""
        retentionHours = try values.decodeIfPresent(Int.self, forKey: .retentionHours) ?? 0
        smtpPort = try values.decodeIfPresent(Int.self, forKey: .smtpPort) ?? 0
        archived = try values.decodeIfPresent(Bool.self, forKey: .archived) ?? false
    }

    func title(_ name: String) -> String { displayName.isEmpty ? name : displayName }
}

struct ProjectPreferences: Codable, Sendable, Equatable {
    var pinned = false
    var badge = "unread"
    var showHealth = true
    var notifications = "all"
    var previousNotifications: String?
    var sound = "default"
    var mutedUntil: Date?
    var temporarilyMuted: Bool { mutedUntil.map { $0 > .now } ?? false }
    var quiet = false
    var quietStart = 22
    var quietEnd = 7
    var groupByRun = false
    var workstation = ""
    var view = "all"

    func allows(_ message: Message, hour: Int) -> Bool {
        if temporarilyMuted { return false }
        if quiet {
            let muted = quietStart < quietEnd
                ? (quietStart..<quietEnd).contains(hour)
                : hour >= quietStart || hour < quietEnd
            if muted { return false }
        }
        switch notifications {
        case "off": return false
        case "issues": return !message.issues.isEmpty
        case "errors": return message.hasErrors
        default: return true
        }
    }
}

struct ProjectCatalog: Decodable, Sendable {
    let projects: [String: [String]]
    let projectSettings: [String: ProjectOptions]?
}

enum ProjectAction: String, Codable, Sendable {
    case list, preview, hidden, trash, restore, save, unsave
}

// Project headers and test runs have no projectSender. They must never be
// reclassified when an address changes ownership or an inbox is merged.
struct ProjectMatcher {
    private let assignments: [String: String]
    private var senders = [String: String]()
    private var domains = [String: String]()
    private var recipients = [String: String]()
    private var keywords = [(String, String)]()

    init(_ rules: [String: [String]], _ options: [String: ProjectOptions], assignments: [String: String] = [:]) {
        self.assignments = assignments
        for name in rules.keys.sorted() {
            for address in rules[name] ?? [] { senders[address.lowercased()] = name }
            guard let detail = options[name] else { continue }
            for domain in detail.domains { domains[domain.lowercased()] = name }
            for recipient in detail.recipients { recipients[recipient.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] = name }
            for word in detail.keywords where !word.isEmpty { keywords.append((word.lowercased(), name)) }
        }
    }

    func project(for message: Message) -> String {
        guard !message.hasRun, message.projectHeader != true, message.projectSender != nil || message.project == "Unsorted" else { return message.project }
        if let project = assignments[message.id] { return project }
        let address = message.projectSender?.lowercased() ?? ""
        if let project = senders[address] { return project }
        if let at = address.lastIndex(of: "@") {
            var domain = address[address.index(after: at)...]
            if let project = domains[String(domain)] { return project }
            while domain.contains(".") {
                if let project = domains["*." + domain] { return project }
                domain = domain.drop(while: { $0 != "." }).dropFirst()
            }
        }
        for recipient in message.rcptTo ?? [] {
            if let project = recipients[recipient.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] { return project }
        }
        if !keywords.isEmpty {
            let subject = message.subject.lowercased()
            if let match = keywords.first(where: { subject.contains($0.0) }) { return match.1 }
        }
        return "Unsorted"
    }

    static func suggestions(in messages: [Message]) -> [(domain: String, count: Int)] {
        var counts: [String: Int] = [:]
        for item in messages where item.project == "Unsorted" {
            guard let sender = item.projectSender, let at = sender.lastIndex(of: "@") else { continue }
            let domain = sender[sender.index(after: at)...].lowercased()
            if !domain.isEmpty { counts[domain, default: 0] += 1 }
        }
        return counts.filter { $0.value >= 2 }
            .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .map { ($0.key, $0.value) }
    }
}

extension Message {
    func environmentLabel(_ options: ProjectOptions?) -> String? {
        if let mode = options?.environment, !mode.isEmpty, mode.lowercased() != "auto" { return mode.capitalized }
        let hints = ([workstation, runName ?? "", projectSender ?? ""] + labels +
            addresses.compactMap { URL(string: $0)?.host }).joined(separator: " ")
            .lowercased().split { !$0.isLetter && !$0.isNumber }
        let tokens = Set(hints)
        if !tokens.isDisjoint(with: ["staging", "stage", "uat", "preview", "qa"]) { return "Staging" }
        if !tokens.isDisjoint(with: ["dev", "development", "localhost", "local", "test"]) ||
            addresses.contains(where: { URL(string: $0).map(LinkTarget.isLoopback) == true }) { return "Development" }
        if !tokens.isDisjoint(with: ["prod", "production", "live"]) { return "Production" }
        return nil
    }

    func checked(for options: ProjectOptions?) -> Message {
        var result = self
        var checks = (findings ?? []).filter { !$0.rule.hasPrefix("project.") }
        if let options {
            if !options.expectedSender.isEmpty {
                let actual = from.isEmpty ? mailFrom : from
                let email = actual.split(separator: "<").last.map(String.init) ?? actual
                if email.trimmingCharacters(in: CharacterSet(charactersIn: " >\t")).lowercased() != options.expectedSender.lowercased() {
                    checks.append(Finding(rule: "project.sender", severity: "warning", location: "From",
                                          message: "Unexpected sender", fix: "Expected \(options.expectedSender)."))
                }
            }
            if !options.expectedLinkHost.isEmpty {
                let expected = options.expectedLinkHost.lowercased()
                let unexpected = Set(addresses.compactMap { LinkTarget.webURL($0)?.host?.lowercased() })
                    .filter { $0 != expected && !$0.hasSuffix("." + expected) }
                for host in unexpected.sorted() {
                    checks.append(Finding(rule: "project.link", severity: "warning", location: host,
                                          message: "Link outside \(expected)", fix: "Check the destination for this environment."))
                }
            }
        }
        if !checks.isEmpty || findings != nil { result.findings = checks }
        return result
    }
}

// Local choices follow the reader's inbox, never a fleet-wide edit.
@MainActor @Observable
final class ProjectLibrary {
    private let defaults: UserDefaults
    private var key = ""
    private var preferences: [String: ProjectPreferences] = [:]
    private(set) var readIDs = Set<String>()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func select(_ source: String) {
        let namespace = "Mailcatcher.projects." + source
        guard namespace != key else { return }
        key = namespace
        let data = defaults.data(forKey: key) ?? Data()
        preferences = (try? JSONDecoder().decode([String: ProjectPreferences].self, from: data)) ?? [:]
        readIDs = Set(defaults.stringArray(forKey: key + ".read") ?? [])
    }

    func preferences(for name: String) -> ProjectPreferences { preferences[name] ?? ProjectPreferences() }

    func set(_ value: ProjectPreferences?, for name: String) {
        preferences[name] = value
        if !key.isEmpty { defaults.set(try? JSONEncoder().encode(preferences), forKey: key) }
    }

    func mark(_ ids: [String], read: Bool) {
        guard !ids.isEmpty else { return }
        if read { readIDs.formUnion(ids) } else { readIDs.subtract(ids) }
        // Retain the most recent capture IDs even while switching filters.
        if readIDs.count > 20_000 { readIDs = Set(readIDs.sorted().suffix(20_000)) }
        if !key.isEmpty { defaults.set(Array(readIDs), forKey: key + ".read") }
    }
}
