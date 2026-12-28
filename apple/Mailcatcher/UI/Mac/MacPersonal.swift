#if os(macOS)
import SwiftUI

struct Star: Codable, Equatable { var note = ""; var collections: [String] = []; var added = Date.now }

struct SmartFolder: Codable, Equatable, Identifiable {
    var id = UUID().uuidString
    var name = ""
    var any = false
    /// Rule name to value, such as "Environment" to "Production".
    var rules: [String: String] = [:]
    /// Set when saved from a search. Keeps its words, place and filters.
    var search: String?
    var project: String?
    var station: String?
    var unread = false
    var issues = false
    /// A copy of the smart folder a search was saved in.
    var inside: [SmartFolder]?
}

struct StationAlerts: Codable, Equatable { var minutes = 5; var queue = true }

/// Choices that belong to one person on one Mac. Follows the connected inbox.
@MainActor @Observable
final class MacPersonal {
    private struct Saved: Codable {
        var stars: [String: Star] = [:]
        var folders: [SmartFolder]?
        var separate: Set<String> = []
        var hiddenSuggestions: Set<String> = []
        var alerts: [String: StationAlerts] = [:]
        var collections: [String]?
        /// Mailcatcher project to the folder an agent should work in.
        var folderFor: [String: String] = [:]
        var fixTarget: String?
    }
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var key = ""
    private var saved = Saved() { didSet { write() } }

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func select(_ source: String) {
        let next = "Mailcatcher.personal." + source
        guard next != key else { return }
        key = ""
        saved = defaults.data(forKey: next).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved()
        key = next
    }
    private func write() { if !key.isEmpty { defaults.set(try? JSONEncoder().encode(saved), forKey: key) } }

    static let starterFolders = [
        SmartFolder(id: "signin", name: "Sign-in emails", rules: ["Kind": "Sign-in"]),
        SmartFolder(id: "failed", name: "Failed checks", rules: ["Checks": "Has warnings"]),
        SmartFolder(id: "pdf", name: "Emails with PDFs", rules: ["Attachment": "Has a PDF"])
    ]
    var stars: [String: Star] { get { saved.stars } set { saved.stars = newValue } }
    var folders: [SmartFolder] { get { saved.folders ?? Self.starterFolders } set { saved.folders = newValue } }
    var collections: [String] { get { saved.collections ?? ["Regression", "Client demo", "Good examples"] } set { saved.collections = newValue } }
    /// Digests someone marked as not a duplicate.
    var separate: Set<String> { get { saved.separate } set { saved.separate = newValue } }
    var hiddenSuggestions: Set<String> { get { saved.hiddenSuggestions } set { saved.hiddenSuggestions = newValue } }
    func alerts(for station: String) -> StationAlerts { saved.alerts[station] ?? StationAlerts() }
    func setAlerts(_ value: StationAlerts, for station: String) { saved.alerts[station] = value }
    var folderFor: [String: String] { get { saved.folderFor } set { saved.folderFor = newValue } }
    var fixTarget: String? { get { saved.fixTarget } set { saved.fixTarget = newValue } }
}

/// Everything the Mac window, its menus and the menu bar item share.
@MainActor @Observable
final class MacModel {
    let state = MacState()
    let data = MacData()
    let personal = MacPersonal()
    let commands = ProjectCommands()
}

extension View {
    func macModel(_ model: MacModel) -> some View {
        environment(model.state).environment(model.data).environment(model.personal).environment(model.commands)
    }
}
#endif
