#if os(macOS)
import SwiftUI

/// Shared settings and history that several views need. `Mailbox` still owns
/// mail. Everything here comes from the relay when paired, or this Mac's own
/// listener, and is empty when that service is too old.
@MainActor @Observable
final class MacData {
    @ObservationIgnored weak var mailbox: Mailbox?
    private(set) var templates: [MailTemplate] = []
    private(set) var library = Library.empty
    private(set) var problem: String?
    @ObservationIgnored private var changeCache: [String: ChangeList] = [:]
    @ObservationIgnored private var versions: [String: Message] = [:]
    @ObservationIgnored private var newest = ""
    @ObservationIgnored private var source: Client?

    /// The service that owns shared settings.
    var client: Client? { mailbox?.relay ?? mailbox?.local }
    var status: ServiceStatus? { mailbox?.relay == nil ? mailbox?.nearby.status : mailbox?.fleet.status }
    func supports(_ feature: String) -> Bool { status?.supports(feature) == true }

    /// Call after each inbox refresh. Only asks for what can have changed.
    func refresh() async {
        guard let client else { templates = []; library = .empty; return }
        if source != client { source = client; reset() }
        do {
            if supports("library"), let revision = status?.libraryRevision, revision != library.revision {
                let next = try await client.library()
                guard client == self.client else { return }
                library = next
            }
            let latest = mailbox?.messages.first?.id ?? ""
            if supports("templates"), latest != newest || templates.isEmpty {
                let next = try await client.templates()
                guard client == self.client else { return }
                templates = next
                newest = latest
            }
            problem = nil
        } catch is CancellationError {
        } catch { problem = error.localizedDescription }
    }

    private func reset() {
        templates = []; library = .empty; changeCache = [:]; versions = [:]; newest = ""
    }

    // MARK: Templates and changes

    func template(for message: Message) -> MailTemplate? {
        templates.first { $0.project == message.project && !$0.suggested && !message.template.isEmpty && $0.name == message.template }
            ?? templates.first { $0.project == message.project && $0.versions.contains { $0.messageId == message.id } }
            ?? templates.first { $0.project == message.project && message.layout?.isEmpty == false && $0.versions.contains { $0.layout == message.layout && $0.excluded != true } }
    }

    static func source(_ template: MailTemplate, _ number: Int) -> String { "version:\(template.id):\(number)" }

    func changes(_ id: String, since source: String) async throws -> ChangeList {
        let key = id + "\n" + source
        if let known = changeCache[key] { return known }
        guard let client, supports("changes") else { throw ClientError("Update the relay to compare versions.") }
        let list = try await client.changes(id, since: source)
        if changeCache.count > 60 { changeCache.removeAll() }
        changeCache[key] = list
        return list
    }

    /// Loads either kind of source used by `CompareRequest`.
    func load(_ source: String) async throws -> Message {
        guard source.hasPrefix("version:") else {
            guard let mailbox else { throw ClientError("Connect to an inbox first.") }
            return try await mailbox.message(source)
        }
        if let known = versions[source] { return known }
        let parts = source.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard let client, parts.count == 3, let number = Int(parts[2]) else { throw ClientError("This version is no longer available.") }
        let message = try await client.templateVersion(parts[1], number)
        if versions.count > 12 { versions.removeAll() }
        versions[source] = message
        return message
    }

    func editTemplate(_ id: String, _ edit: Client.TemplateEdit) async throws {
        guard let client else { throw ClientError("Connect to an inbox first.") }
        try await client.editTemplate(id, edit)
        templates = try await client.templates()
    }

    // MARK: Shared settings

    func ignored(in template: String?) -> Set<String> {
        guard let template else { return [] }
        return Set(library.items.ignored?[template]?.ids ?? [])
    }

    func setIgnored(_ id: String, _ on: Bool, in template: String) async throws {
        let old = library.items.ignored?[template]
        var ids = Set(old?.ids ?? [])
        if on { ids.insert(id) } else { ids.remove(id) }
        try await save("ignored", template, ids.isEmpty ? nil : IgnoredChanges(ids: ids.sorted()), previous: old)
    }

    func save<Value: Encodable & Sendable>(_ kind: String, _ key: String, _ value: Value?, previous: Value?) async throws {
        guard let client, supports("library") else { throw ClientError("Update the relay to save this for your fleet.") }
        try await client.saveLibrary(kind, key, value, previous: previous)
        library = try await client.library()
    }
}
#endif
