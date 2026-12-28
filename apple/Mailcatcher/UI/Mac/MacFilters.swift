#if os(macOS)
import SwiftUI

/// What the filter menu narrows the list by, besides unread and issues.
struct InboxFilters: Equatable, Sendable {
    enum Run: Hashable, Sendable {
        case ordinary, test(station: String, id: String)

        /// How a smart folder remembers it.
        var saved: String {
            switch self {
            case .ordinary: ""
            case .test(let station, let id): station + "\n" + id
            }
        }
        init(saved: String) {
            let parts = saved.split(separator: "\n", maxSplits: 1).map(String.init)
            self = parts.count == 2 ? .test(station: parts[0], id: parts[1]) : .ordinary
        }
    }
    var run: Run?
    var tags = Set<String>()
    var saved = false
    var station = ""
    var environment = ""

    var active: Bool { self != InboxFilters() }
}

struct ProjectEdit: Identifiable, Equatable {
    /// Empty makes a new project.
    var name = ""
    var tab: ProjectTab = .appearance
    var id: String { name + tab.rawValue }
}

/// Inbox state that isn't part of the mock-up's own `S`.
@MainActor @Observable
final class InboxState {
    var filters = InboxFilters()
    /// The place those filters were set for, so coming back from Fleet keeps them.
    var place: MacScope?
    /// The smart folder being made or changed.
    var draft = SmartFolder()
    var project: ProjectEdit?
    /// What ⌘K holds while it is open.
    var query = SearchQuery()
    /// Set to put the cursor in the list's search field.
    var finding = false
    /// Set to give the list the keyboard.
    var browsing = false
    /// A sidebar row that just received something, so it can glow once.
    var gained: MacScope?
    /// When someone last looked at the menu bar panel.
    var seen = Date.now
    /// Emails on their way to Trash, hidden before the service answers.
    var leaving = Set<String>()
}

// MARK: Environment

/// Where an email came from, whether a person said so, and why.
struct MailEnvironment: Equatable, Sendable {
    static let names = ["Development", "Staging", "Production", "Unknown"]
    static let palette = ["#2277dd", "#1b7a37", "#ad6200", "#cc2f2a", "#8a34bd", "#64646b"]
    enum Source: Equatable, Sendable { case correction, project, suggestion }

    var name: String
    var source: Source
    var reason: String

    /// A person chose it, on the label or in Project Settings.
    var confirmed: Bool { source != .suggestion }
    var short: String { name == "Development" ? "Dev" : name }
    static func color(_ name: String) -> String {
        switch name {
        case "Development": palette[0]
        case "Staging": palette[2]
        case "Production": palette[3]
        default: palette[5]
        }
    }

    static func key(_ message: Message) -> String { message.project + "\n" + message.workstation }

    /// A correction for this project and workstation wins, then Project
    /// Settings, then the hints older versions already used.
    static func of(_ message: Message, options: ProjectOptions?, correction: String? = nil, project: String? = nil, station: String? = nil) -> MailEnvironment {
        let title = project ?? message.project, place = station ?? message.workstation
        if let correction, !correction.isEmpty {
            return .init(name: correction, source: .correction, reason: "You set this for \(title) mail from \(place).")
        }
        guard let name = message.environmentLabel(options) else {
            return .init(name: "Unknown", source: .suggestion, reason: "Nothing in this email says where it came from.")
        }
        if let mode = options?.environment, !mode.isEmpty, mode.lowercased() != "auto" {
            return .init(name: name, source: .project, reason: "Project Settings sets this for all \(title) mail.")
        }
        return .init(name: name, source: .suggestion, reason: evidence(for: name, in: message, station: place))
    }

    private static let hints: [String: Set<String>] = [
        "Staging": ["staging", "stage", "uat", "preview", "qa"],
        "Development": ["dev", "development", "localhost", "local", "test"],
        "Production": ["prod", "production", "live"]
    ]

    private static func evidence(for name: String, in message: Message, station: String) -> String {
        let words = hints[name] ?? []
        func says(_ text: String) -> Bool {
            !words.isDisjoint(with: text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
        }
        var found = [String]()
        let hosts = message.addresses.compactMap { address -> String? in
            guard let url = URL(string: address), let host = url.host else { return nil }
            return says(host) || (name == "Development" && LinkTarget.isLoopback(url)) ? host : nil
        }
        if let host = hosts.first { found.append("\(Set(hosts).count == 1 ? "the link opens" : "links open") \(host)") }
        if says(message.workstation) { found.append("\(station) is named \(name.lowercased())") }
        if message.labels.contains(where: says) { found.append("this email is tagged \(name.lowercased())") }
        if says(message.runName ?? "") { found.append("its run is named \(message.runName ?? "")") }
        // The domain is enough. The whole address belongs in the reader.
        if found.isEmpty, let sender = message.projectSender, says(sender) { found.append("it was sent from \(sender.split(separator: "@").last.map(String.init) ?? "a \(name.lowercased()) address")") }
        guard let first = found.first else { return "Its details look like \(name.lowercased())." }
        return first.prefix(1).uppercased() + first.dropFirst() + (found.count > 1 ? " and " + found[1] : "") + "."
    }
}

// MARK: Rules

/// Everything a rule needs besides the email itself. Plain values, so the
/// sidebar counts, the list, the folder card and ⌘K always agree.
struct InboxContext: Sendable {
    var options: [String: ProjectOptions] = [:]
    /// `PROJECT\nWORKSTATION` to a corrected environment.
    var corrections: [String: String] = [:]
    var alias: (local: String, fleet: String)?
    var starred = Set<String>()
    var saved = Set<String>()
    var read = Set<String>()
    /// The name of a template someone named, by message ID and by
    /// `PROJECT\nLAYOUT`.
    var templates: [String: String] = [:]
    /// The service says which emails sign someone in. Without it, use words.
    var knowsActions = false

    func template(_ message: Message) -> String? { templates[message.id] ?? message.layout.flatMap { templates[message.project + "\n" + $0] } }
    func title(_ project: String) -> String { options[project]?.title(project) ?? project }
    func station(_ name: String) -> String { name == alias?.local ? alias?.fleet ?? name : name }
    func same(_ a: String, _ b: String) -> Bool { station(a) == station(b) }
    func environment(_ message: Message) -> MailEnvironment {
        .of(message, options: options[message.project], correction: corrections[MailEnvironment.key(message)],
            project: title(message.project), station: station(message.workstation))
    }
}

enum InboxRules {
    static let names = ["Kind", "Environment", "Checks", "Project", "Workstation", "Attachment"]

    static func includes(_ message: Message, in scope: MacScope, folders: [SmartFolder], _ context: InboxContext) -> Bool {
        switch scope {
        case .inbox: true
        case .starred: context.starred.contains(message.id)
        case .folder(let id): folders.first { $0.id == id }.map { matches(message, $0, context) } ?? false
        case .project(let name): message.project == name
        case .station(let name): context.same(message.workstation, name)
        }
    }

    static func matches(_ message: Message, _ filters: InboxFilters, _ context: InboxContext) -> Bool {
        switch filters.run {
        case nil: break
        case .ordinary: if message.hasRun { return false }
        case .test(let station, let id): if message.run != id || !context.same(message.workstation, station) { return false }
        }
        return filters.tags.isSubset(of: message.labels) && (!filters.saved || context.saved.contains(message.id))
            && (filters.station.isEmpty || context.same(message.workstation, filters.station))
            && (filters.environment.isEmpty || context.environment(message).name == filters.environment)
    }

    static func matches(_ message: Message, _ folder: SmartFolder, _ context: InboxContext) -> Bool {
        let rules = folder.rules.filter { !$0.value.isEmpty && $0.value != "Any" }
        let hit = rules.isEmpty || (folder.any ? rules.contains { passes(message, $0.key, $0.value, context) }
                                               : rules.allSatisfy { passes(message, $0.key, $0.value, context) })
        // What a saved search remembers always applies, even with "any" rules.
        return hit && contains(message, folder.search ?? "", context)
            && folder.project.map { message.project == $0 } ?? true
            && folder.station.map { context.same(message.workstation, $0) } ?? true
            && (!folder.unread || !context.read.contains(message.id))
            && (!folder.issues || !message.issues.isEmpty)
            && (folder.inside ?? []).allSatisfy { matches(message, $0, context) }
    }

    /// The words as typed, anywhere. Or each word at the start of one, in any
    /// order, so "bb st" finds BB Studio without finding Webbuildr.
    static func contains(_ message: Message, _ search: String, _ context: InboxContext) -> Bool {
        let words = search.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return true }
        let text = ([message.subject, message.from, message.to, message.project, context.title(message.project),
                     message.workstation, context.station(message.workstation), message.run, message.runName ?? "",
                     message.template, message.experiment] + message.labels + files(message).map(\.name)).joined(separator: "\n")
        if text.localizedStandardContains(words.joined(separator: " ")) { return true }
        return words.count > 1 && words.allSatisfy { starts(in: text, $0) }
    }

    private static func starts(in text: String, _ word: Substring) -> Bool {
        var rest = text.startIndex..<text.endIndex
        while let hit = text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive], range: rest) {
            if hit.lowerBound == text.startIndex { return true }
            let before = text[text.index(before: hit.lowerBound)]
            if !before.isLetter && !before.isNumber { return true }
            rest = text.index(after: hit.lowerBound)..<text.endIndex
        }
        return false
    }

    /// What someone attached. A picture the email draws from a content ID isn't.
    static func files(_ message: Message) -> [Attachment] {
        message.files.filter { $0.cid.isEmpty || !$0.type.lowercased().hasPrefix("image/") }
    }

    static func hasPDF(_ message: Message) -> Bool {
        files(message).contains { $0.type.lowercased() == "application/pdf" || $0.name.lowercased().hasSuffix(".pdf") }
    }

    private static func passes(_ message: Message, _ rule: String, _ value: String, _ context: InboxContext) -> Bool {
        switch rule {
        case "Kind": isKind(message, value, context)
        case "Environment": context.environment(message).name == value
        case "Checks": value == "Passed" ? message.findings != nil && message.issues.isEmpty : !message.issues.isEmpty
        case "Project": message.project == value
        case "Workstation": context.same(message.workstation, value)
        case "Attachment": value == "Has a PDF" ? hasPDF(message) : !files(message).isEmpty
        // Remembered by Save as Smart Folder.
        case "Run": matches(message, InboxFilters(run: .init(saved: value)), context)
        case "Tags": Set(value.components(separatedBy: "\n")).isSubset(of: message.labels)
        case "Saved": context.saved.contains(message.id)
        case "Starred": context.starred.contains(message.id)
        // From a newer version. Matching nothing is safer than matching all.
        default: false
        }
    }

    private static func isKind(_ message: Message, _ kind: String, _ context: InboxContext) -> Bool {
        if kind == "Sign-in", message.action != nil || context.knowsActions { return message.action != nil }
        let name = message.template.isEmpty ? context.template(message) ?? message.subject : message.template
        let words = Set(name.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
        switch kind {
        case "Sign-in":
            return !words.isDisjoint(with: ["signin", "login", "password", "passcode", "verification", "verify", "otp"])
                || words.isSuperset(of: ["sign", "in"]) || words.isSuperset(of: ["log", "in"]) || words.isSuperset(of: ["magic", "link"])
        case "Quote": return !words.isDisjoint(with: ["quote", "quotes", "quotation", "estimate", "estimates", "proposal", "proposals"])
        case "Billing": return !words.isDisjoint(with: ["invoice", "invoices", "payment", "payments", "billing", "receipt", "receipts", "refund", "refunds", "subscription"])
        default: return false
        }
    }

    /// A folder that keeps the words, the place and every filter on screen now.
    static func folder(name: String, search: String, scope: MacScope, filters: InboxFilters, unread: Bool, issues: Bool, folders: [SmartFolder]) -> SmartFolder {
        var folder = SmartFolder(name: name)
        folder.search = search.isEmpty ? nil : search
        folder.unread = unread
        folder.issues = issues
        switch scope {
        case .inbox: break
        case .starred: folder.rules["Starred"] = "Yes"
        case .project(let name): folder.project = name
        case .station(let name): folder.station = name
        // A copy, so this folder still works after the first one is deleted.
        case .folder(let id): folder.inside = folders.filter { $0.id == id }
        }
        if !filters.environment.isEmpty { folder.rules["Environment"] = filters.environment }
        if !filters.station.isEmpty { folder.rules["Workstation"] = filters.station }
        if !filters.tags.isEmpty { folder.rules["Tags"] = filters.tags.sorted().joined(separator: "\n") }
        if filters.saved { folder.rules["Saved"] = "Yes" }
        if let run = filters.run { folder.rules["Run"] = run == .ordinary ? "Ordinary" : run.saved }
        return folder
    }

    /// What a saved search remembers that the card has no menu for.
    static func remembered(_ folder: SmartFolder, _ context: InboxContext) -> [String] {
        var parts = [String]()
        if let search = folder.search { parts.append("contains “\(search)”") }
        if let project = folder.project { parts.append("in \(context.title(project))") }
        if let station = folder.station { parts.append("from \(context.station(station))") }
        if let inside = folder.inside?.first { parts.append("in \(inside.name)") }
        if folder.rules["Starred"] != nil { parts.append("starred") }
        if folder.rules["Saved"] != nil { parts.append("saved examples") }
        if let tags = folder.rules["Tags"] { parts.append("tagged " + tags.replacingOccurrences(of: "\n", with: ", ")) }
        if let run = folder.rules["Run"] {
            if case .test(let station, let id) = InboxFilters.Run(saved: run) { parts.append("run \(id.prefix(8)) on \(context.station(station))") } else { parts.append("ordinary mail") }
        }
        if folder.unread { parts.append("unread") }
        if folder.issues { parts.append("with issues") }
        return parts
    }
}

// MARK: Search filters

/// A filter offered while someone types in ⌘K.
enum SearchToken: Hashable, Sendable {
    case station(String), project(String), pdf

    func matches(_ message: Message, _ context: InboxContext) -> Bool {
        switch self {
        case .station(let name): context.same(message.workstation, name)
        case .project(let name): message.project == name
        case .pdf: InboxRules.hasPDF(message)
        }
    }

    /// One of each kind at a time. Two workstations could never both match.
    static func offers(for text: String, chosen: [SearchToken], stations: [String], projects: [String], _ context: InboxContext) -> [SearchToken] {
        let words = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard words.count > 1 else { return [] }
        var offers = [SearchToken]()
        if !chosen.contains(where: { if case .station = $0 { true } else { false } }) {
            offers += stations.filter { $0.lowercased().contains(words) }.map(SearchToken.station)
        }
        if !chosen.contains(where: { if case .project = $0 { true } else { false } }) {
            offers += projects.filter { context.title($0).lowercased().contains(words) }.map(SearchToken.project)
        }
        if "pdf".hasPrefix(words), !chosen.contains(.pdf) { offers.append(.pdf) }
        return offers
    }
}

// MARK: Suggestions

/// Several emails from one sender that look like they belong to a project.
struct ProjectSuggestion: Equatable, Sendable {
    let project: String
    let sender: String
    let ids: [String]
    var key: String { project + "\n" + sender }

    /// Offered only when exactly one project already uses the sender's domain.
    static func next(in messages: [Message], rules: [String: [String]], options: [String: ProjectOptions], hidden: Set<String>) -> ProjectSuggestion? {
        func domain(_ address: String) -> String { address.lowercased().split(separator: "@").last.map(String.init) ?? "" }
        var groups = [String: [String]]()
        for message in messages where message.project == "Unsorted" && !message.hasRun && message.projectHeader != true {
            if let sender = message.projectSender?.lowercased(), sender.contains("@") { groups[sender, default: []].append(message.id) }
        }
        for (sender, ids) in groups.filter({ $0.value.count > 1 }).sorted(by: { ($1.value.count, $0.key) < ($0.value.count, $1.key) }) {
            let owners = rules.keys.filter { name in
                name != "Unsorted" && options[name]?.archived != true
                    && ((rules[name] ?? []).contains { domain($0) == domain(sender) } || options[name]?.domains.contains { $0.lowercased() == domain(sender) } == true)
            }
            guard owners.count == 1, let project = owners.first else { continue }
            let next = ProjectSuggestion(project: project, sender: sender, ids: ids)
            if !hidden.contains(next.key) { return next }
        }
        return nil
    }
}
#endif
