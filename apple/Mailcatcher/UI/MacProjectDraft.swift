#if os(macOS)
import Foundation
import Observation

enum ProjectRule: CaseIterable, Hashable {
    case sender, domain, recipient, keyword, tag

    var title: String {
        switch self {
        case .sender: "Senders"
        case .domain: "Domains"
        case .recipient: "Recipients"
        case .keyword: "Subject keywords"
        case .tag: "Automatic tags"
        }
    }

    var prompt: String {
        switch self {
        case .sender: "Sender email address"
        case .domain: "Sender domain, like example.com"
        case .recipient: "Recipient email address"
        case .keyword: "Word or phrase"
        case .tag: "Tag"
        }
    }

    var limit: Int { self == .tag ? 32 : 256 }

    // Nil means the entry can't be used. Callers explain what to type instead.
    func normalize(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        switch self {
        case .sender, .recipient:
            return ProjectDraft.isAddress(value) ? value : nil
        case .domain:
            if value.hasPrefix("@") { value.removeFirst() }
            let host = value.hasPrefix("*.") ? String(value.dropFirst(2)) : value
            return ProjectDraft.isHost(host) ? value : nil
        case .keyword:
            return (1...128).contains(value.utf8.count) ? value : nil
        case .tag:
            return (1...64).contains(value.utf8.count) ? value : nil
        }
    }

    var correction: String {
        switch self {
        case .sender, .recipient: "Enter a full email address, like team@example.com."
        case .domain: "Enter a domain, like example.com."
        case .keyword: "Use a word or phrase up to 128 bytes."
        case .tag: "Use a tag up to 64 bytes."
        }
    }

    func separates(_ character: Character) -> Bool {
        switch self {
        case .keyword: false
        case .tag: character == ","
        default: character == "," || character == ";" || character.isWhitespace
        }
    }
}

struct ProjectProblem: Equatable {
    let tab: ProjectTab
    let message: String
}

enum ProjectConflict {
    case connection, changed, removed
}

@MainActor @Observable
final class ProjectDraft {
    let mailbox: Mailbox
    let project: String
    private let connection: URL?
    private var previous: [String]?
    private var previousOptions: ProjectOptions?
    private var previousPreferences: ProjectPreferences

    var name = ""
    var senders: [String]
    var options: ProjectOptions
    var preferences: ProjectPreferences
    var usesPort = false
    var port = ""
    var entries: [ProjectRule: String] = [:]
    var entryErrors: [ProjectRule: String] = [:]
    private(set) var saving = false
    var error: String?

    init(mailbox: Mailbox, project: String, suggestedDomain: String?) {
        self.mailbox = mailbox
        self.project = project
        connection = mailbox.relay?.base
        let rules = project.isEmpty ? nil : mailbox.projectRules?[project]
        let settings = project.isEmpty ? nil : mailbox.projectOptions?[project]
        let local = project.isEmpty ? ProjectPreferences() : mailbox.preferences(for: project)
        previous = rules
        previousOptions = settings
        previousPreferences = local
        senders = rules ?? []
        options = settings ?? ProjectOptions()
        preferences = local
        loadPort()
        if let suggestedDomain, supportsOptions {
            entries[.domain] = suggestedDomain
            add(.domain)
        }
    }

    var isNew: Bool { project.isEmpty }
    var target: String { isNew ? name.trimmingCharacters(in: .whitespacesAndNewlines) : project }
    var title: String {
        let label = options.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return !label.isEmpty ? label : !target.isEmpty ? target : "New Project"
    }
    var supportsRules: Bool { mailbox.projectRules != nil }
    var supportsOptions: Bool { mailbox.projectOptions != nil }
    var canDelete: Bool { previous != nil }
    // A relay rejects project ports. Only a listener can open one.
    var canAddPort: Bool { supportsOptions && mailbox.nearby.status?.projectSettings != nil && mailbox.listening }
    var savedPort: Int { previousOptions?.smtpPort ?? 0 }

    // MARK: Rules

    func values(_ rule: ProjectRule) -> [String] {
        switch rule {
        case .sender: senders
        case .domain: options.domains
        case .recipient: options.recipients
        case .keyword: options.keywords
        case .tag: options.autoTags
        }
    }

    private func set(_ values: [String], for rule: ProjectRule) {
        switch rule {
        case .sender: senders = values
        case .domain: options.domains = values
        case .recipient: options.recipients = values
        case .keyword: options.keywords = values
        case .tag: options.autoTags = values
        }
    }

    func add(_ rule: ProjectRule) {
        let parts = (entries[rule] ?? "").split(whereSeparator: rule.separates).map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        var list = values(rule)
        var rejected: [String] = []
        entryErrors[rule] = nil
        for part in parts {
            guard let value = rule.normalize(part) else {
                rejected.append(part)
                entryErrors[rule] = rule.correction
                continue
            }
            guard !list.contains(value) else { continue }
            if let owner = owner(of: value, rule) {
                rejected.append(part)
                entryErrors[rule] = "\(value) belongs to \(owner). Remove it there first."
            } else if list.count >= rule.limit {
                rejected.append(part)
                entryErrors[rule] = "Use up to \(rule.limit) entries."
            } else {
                list.append(value)
            }
        }
        set(list, for: rule)
        entries[rule] = rejected.joined(separator: ", ")
        error = nil
    }

    func add(_ value: String, to rule: ProjectRule) {
        let typed = entries[rule]
        entries[rule] = value
        add(rule)
        if entryErrors[rule] == nil { entries[rule] = typed }
    }

    func remove(_ value: String, from rule: ProjectRule) {
        set(values(rule).filter { $0 != value }, for: rule)
        error = nil
    }

    private func owner(of value: String, _ rule: ProjectRule) -> String? {
        func search(_ field: KeyPath<ProjectOptions, [String]>) -> String? {
            mailbox.projectOptions?.first { $0.key != target && $0.value[keyPath: field].contains(value) }?.key
        }
        let name: String? = switch rule {
        case .sender: mailbox.projectRules?.first { $0.key != target && $0.value.contains(value) }?.key
        case .domain: search(\.domains)
        case .recipient: search(\.recipients)
        case .keyword, .tag: nil
        }
        return name.map { mailbox.projectOptions?[$0]?.title($0) ?? $0 }
    }

    struct Suggestion: Identifiable {
        let address: String
        let domain: String
        var count: Int
        var id: String { address }
    }

    var suggestions: [Suggestion] {
        var found: [Suggestion] = []
        for message in mailbox.messages where message.project == "Unsorted" {
            guard let address = message.projectSender?.lowercased(), let at = address.lastIndex(of: "@") else { continue }
            let domain = String(address[address.index(after: at)...])
            if senders.contains(address) || options.domains.contains(domain) { continue }
            if let index = found.firstIndex(where: { $0.address == address }) {
                found[index].count += 1
            } else if found.count < 6 {
                found.append(Suggestion(address: address, domain: domain, count: 1))
            }
        }
        return found
    }

    var changedMessages: Int {
        mailbox.previewProject(name: isNew && target.isEmpty ? "New Project" : target, senders: senders, options: result)
    }

    // MARK: Validation

    // The values Save sends, with free-form fields cleaned up.
    var result: ProjectOptions {
        guard supportsOptions else { return ProjectOptions() }
        var result = options
        result.displayName = options.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        result.expectedSender = options.expectedSender.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        result.expectedLinkHost = Self.host(options.expectedLinkHost)
        result.smtpPort = usesPort ? Int(port.trimmingCharacters(in: .whitespaces)) ?? 0 : 0
        return result
    }

    var edited: Bool {
        !name.isEmpty || senders != previous ?? [] || preferences != previousPreferences ||
        supportsOptions && result != previousOptions ?? ProjectOptions() ||
        usesPort != (savedPort != 0) || entries.values.contains { !$0.isEmpty }
    }

    var problem: ProjectProblem? {
        if isNew {
            if target.isEmpty { return ProjectProblem(tab: .appearance, message: "Enter a project name.") }
            if target.utf8.count > 128 || target.rangeOfCharacter(from: .controlCharacters) != nil {
                return ProjectProblem(tab: .appearance, message: "Use a shorter project name.")
            }
            if target.caseInsensitiveCompare("Unsorted") == .orderedSame {
                return ProjectProblem(tab: .appearance, message: "Unsorted is reserved. Choose another name.")
            }
            if mailbox.projectRules?[target] != nil {
                return ProjectProblem(tab: .appearance, message: "\(target) already exists. Choose another name.")
            }
        }
        guard supportsOptions else { return nil }
        let result = result
        if result.displayName.utf8.count > 128 || result.displayName.rangeOfCharacter(from: .controlCharacters) != nil {
            return ProjectProblem(tab: .appearance, message: "Use a shorter display name.")
        }
        if !result.expectedSender.isEmpty && !Self.isAddress(result.expectedSender) {
            return ProjectProblem(tab: .testing, message: "Enter the expected sender as an email address.")
        }
        if !result.expectedLinkHost.isEmpty && !Self.isHost(result.expectedLinkHost) {
            return ProjectProblem(tab: .testing, message: "Enter a link host, like staging.example.com.")
        }
        if let message = portProblem { return ProjectProblem(tab: .testing, message: message) }
        return nil
    }

    private var portProblem: String? {
        let port = result.smtpPort
        guard usesPort, port != savedPort || port == 0 else { return nil }
        guard (1024...65535).contains(port) else { return "Enter an SMTP port from 1024 to 65535." }
        let listener = mailbox.nearby.status?.smtp?.split(separator: ":").last.flatMap { Int($0) }
        if port == listener || port == mailbox.local?.base.port { return "Mailcatcher already uses port \(port)." }
        if let other = mailbox.projectOptions?.first(where: { $0.key != target && $0.value.smtpPort == port }) {
            return "\(other.value.title(other.key)) already uses port \(port)."
        }
        return nil
    }

    nonisolated static func isAddress(_ value: String) -> Bool {
        value.utf8.count <= 254 && value.range(of: #"^[^\s@<>,;:"()]+@[^\s@<>,;:"()]+$"#, options: .regularExpression) != nil
    }

    nonisolated static func isHost(_ value: String) -> Bool {
        value.utf8.count <= 253 && !value.contains("..") &&
        value.range(of: #"^[\p{L}\p{N}]([\p{L}\p{N}.-]*[\p{L}\p{N}])?$"#, options: .regularExpression) != nil
    }

    // Accept a pasted link, then keep only its host. Validation reports leftovers.
    static func host(_ raw: String) -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !value.isEmpty else { return "" }
        return URLComponents(string: value.contains("://") ? value : "https://" + value)?.host ?? value
    }

    // MARK: Retention

    var hostRetention: TimeInterval? {
        (mailbox.relay == nil ? mailbox.nearby : mailbox.fleet).status?.retention
    }

    private func window(_ hours: Int) -> TimeInterval {
        let host = hostRetention ?? .infinity
        return hours > 0 ? min(host, Double(hours) * 3600) : host
    }

    // The service hides mail past a project's limit, except saved examples.
    // Count mail that new rules would move into the project too.
    var agingMessages: Int {
        guard supportsOptions, result.retentionHours > 0, !target.isEmpty else { return 0 }
        var rules = mailbox.projectRules ?? [:]
        var settings = mailbox.projectOptions ?? [:]
        rules[target] = senders
        settings[target] = result
        let matcher = ProjectMatcher(rules, settings, assignments: mailbox.projectAssignments)
        let cutoff = Date.now.addingTimeInterval(-window(result.retentionHours))
        let oldCutoff = Date.now.addingTimeInterval(-window(previousOptions?.retentionHours ?? 0))
        let examples = mailbox.savedIDs
        return mailbox.messages.filter {
            // Someone restored any visible mail that is already past the old limit.
            let restored = $0.project == target && $0.capturedAt <= oldCutoff
            return $0.capturedAt <= cutoff && !restored && !examples.contains($0.id) && matcher.project(for: $0) == target
        }.count
    }

    // MARK: Changes from other devices

    var conflict: ProjectConflict? {
        guard !saving else { return nil }
        if mailbox.relay?.base != connection { return .connection }
        guard !isNew, let rules = mailbox.projectRules else { return nil }
        if previous != nil && rules[project] == nil { return .removed }
        if rules[project] != previous { return .changed }
        if let latest = mailbox.projectOptions, latest[project] != previousOptions { return .changed }
        return nil
    }

    // Keep each edited field and take the service's value for the rest.
    func merge() {
        let latestSenders = mailbox.projectRules?[project]
        let latestOptions = mailbox.projectOptions?[project]
        let base = previousOptions ?? ProjectOptions()
        let latest = latestOptions ?? ProjectOptions()
        let mine = result
        func field<Value: Equatable>(_ path: WritableKeyPath<ProjectOptions, Value>) {
            if mine[keyPath: path] == base[keyPath: path] { options[keyPath: path] = latest[keyPath: path] }
        }
        senders = Self.combine(senders, base: previous ?? [], latest: latestSenders ?? [])
        if supportsOptions {
            options.domains = Self.combine(options.domains, base: base.domains, latest: latest.domains)
            options.recipients = Self.combine(options.recipients, base: base.recipients, latest: latest.recipients)
            options.keywords = Self.combine(options.keywords, base: base.keywords, latest: latest.keywords)
            options.autoTags = Self.combine(options.autoTags, base: base.autoTags, latest: latest.autoTags)
            field(\.displayName)
            field(\.icon)
            field(\.color)
            field(\.logo)
            field(\.environment)
            field(\.expectedSender)
            field(\.expectedLinkHost)
            field(\.retentionHours)
            field(\.archived)
            if usesPort == (base.smtpPort != 0) && mine.smtpPort == base.smtpPort {
                options.smtpPort = latest.smtpPort
                loadPort()
            }
        }
        previous = latestSenders
        previousOptions = latestOptions
        error = nil
    }

    func discardEdits() {
        previous = mailbox.projectRules?[project]
        previousOptions = mailbox.projectOptions?[project]
        previousPreferences = mailbox.preferences(for: project)
        senders = previous ?? []
        options = previousOptions ?? ProjectOptions()
        preferences = previousPreferences
        entries = [:]
        entryErrors = [:]
        error = nil
        loadPort()
    }

    private static func combine(_ mine: [String], base: [String], latest: [String]) -> [String] {
        latest.filter { mine.contains($0) || !base.contains($0) } +
        mine.filter { !base.contains($0) && !latest.contains($0) }
    }

    private func loadPort() {
        usesPort = options.smtpPort != 0
        port = usesPort ? String(options.smtpPort) : ""
    }

    // MARK: Saving

    // Saving includes any address or tag still in an entry field.
    func commitEntries() -> Bool {
        for rule in ProjectRule.allCases where entries[rule]?.isEmpty == false { add(rule) }
        return !entryErrors.values.contains { !$0.isEmpty }
    }

    func save(remove: Bool = false) async -> Bool {
        guard !saving else { return false }
        saving = true
        error = nil
        do {
            let senders = remove ? [] : senders
            let preferences = remove ? mailbox.preferences(for: target) : currentPreferences
            if !isNew && !remove && senders == (previous ?? []) && result == (previousOptions ?? ProjectOptions()) {
                mailbox.projectLibrary.set(preferences, for: target)
            } else if supportsOptions {
                try await mailbox.saveProjectSettings(
                    name: target, senders: senders, previous: previous,
                    options: remove ? previousOptions ?? ProjectOptions() : result, previousOptions: previousOptions,
                    preferences: preferences, remove: remove)
            } else {
                // Older services store sender rules only.
                try await mailbox.saveProject(name: target, senders: senders, previous: previous, remove: remove)
                if !remove { mailbox.projectLibrary.set(preferences, for: target) }
            }
            // Stay in the saving state while the sheet closes, so our own change
            // doesn't appear as a conflict.
            return true
        } catch is CancellationError {
            error = "The inbox connection changed during the save. Reopen the project to check its settings."
        } catch {
            self.error = error.localizedDescription
            // Fetch the other edit after a conflict, so the banner can offer to merge it.
            await mailbox.refresh()
        }
        saving = false
        return false
    }

    // The sidebar can pin a project or mute it while this editor is open.
    private var currentPreferences: ProjectPreferences {
        var latest = isNew ? ProjectPreferences() : mailbox.preferences(for: project)
        if preferences.notifications == "off" && latest.notifications != "off" {
            latest.previousNotifications = latest.notifications
        }
        func field<Value: Equatable>(_ path: WritableKeyPath<ProjectPreferences, Value>) {
            if preferences[keyPath: path] != previousPreferences[keyPath: path] { latest[keyPath: path] = preferences[keyPath: path] }
        }
        field(\.pinned)
        field(\.badge)
        field(\.showHealth)
        field(\.notifications)
        field(\.sound)
        field(\.mutedUntil)
        field(\.quiet)
        field(\.quietStart)
        field(\.quietEnd)
        field(\.groupByRun)
        field(\.workstation)
        field(\.view)
        return latest
    }
}
#endif
