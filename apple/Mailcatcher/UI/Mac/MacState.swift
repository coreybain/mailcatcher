#if os(macOS)
import SwiftUI

enum MacPlace: Hashable, Sendable { case mail, journeys, templates, fleet }

enum MacScope: Hashable, Sendable {
    case inbox, starred, folder(String), project(String), station(String)
}

enum MacPane: String, CaseIterable, Hashable, Sendable { case checks = "Checks", changes = "Changes", details = "Details", ask = "Ask" }

/// The View As strip above an email.
struct ViewAs: Equatable, Sendable {
    enum Device: String, CaseIterable, Hashable, Sendable {
        case fit = "Fit", desktop = "Desktop", tablet = "Tablet", phone = "Phone"
        var width: CGFloat? { switch self { case .fit: nil; case .desktop: 760; case .tablet: 600; case .phone: 390 } }
    }
    enum Look: String, CaseIterable, Hashable, Sendable { case light = "Light", dark = "Dark", both = "Both" }
    var on = false
    var device: Device = .fit
    /// Set while someone drags the handle, or after.
    var width: CGFloat?
    var look: Look = .light
    var split: CGFloat = 0.5
    var images = true
    var zoom = 100
    var inbox = false
}

/// An outline drawn over part of the email.
struct MailMark: Equatable, Identifiable, Sendable {
    enum Place: Equatable, Sendable { case above, inside, beside, pin }
    var path: String
    var label = ""
    var color: UInt32 = 0x007AFF
    var place: Place = .above
    /// Safe to show in Privacy Mode, because it says nothing from the email.
    var safe = false
    /// Recalculate the label from the contrast on screen, whatever it is now.
    var contrast = false
    var id: String { path }
}

struct CompareRequest: Equatable, Sendable {
    enum Mode: String, CaseIterable, Hashable, Sendable { case slider = "Slider", side = "Side by Side", marks = "Highlights" }
    /// Message IDs, or `version:TEMPLATE_ID:N`. Older first.
    var before: String
    var after: String
    var title: String
    var template: String?
    var duplicate = false
    var mode: Mode = .slider
    var kinds: Set<String> = ["content", "colour", "images", "spacing"]
    var split: CGFloat = 0.5
    var focus: String?
}

enum MacPanel: Equatable, Sendable {
    case search(commands: Bool)
    case quickLook(file: Int, page: Int)
    case update
    case trace(String)
    case test(String)
    case newJourney
    case fixes
}

/// Cards anchored to a control. One at a time, like the mock-up.
enum MacPop: Hashable, Sendable {
    case folder, star, link, environment, assign, filter, display, listener
    case journeyStep(Int), templateName(String), fix
}

struct MacToast: Identifiable {
    let id = UUID()
    let text: String
    var action = "Undo"
    var undo: (@MainActor () -> Void)?
}

@MainActor @Observable
final class MacState {
    var place: MacPlace = .mail
    var scope: MacScope = .inbox
    var selection: String?
    var selected = Set<String>()
    var search = ""
    var expanded = Set<String>()
    var unreadOnly = false
    var issuesOnly = false
    var stacking = MacState.saved("stacking", true) { didSet { MacState.save("stacking", stacking) } }
    var environmentColors = MacState.saved("environmentColors", true) { didSet { MacState.save("environmentColors", environmentColors) } }

    var sidebar = MacState.saved("sidebar", true) { didSet { MacState.save("sidebar", sidebar) } }
    var inspector: MacPane?
    var format: MessageFormat = .preview
    var view = ViewAs()
    var marks: [MailMark] = []
    var finding: String?
    var change: String?
    var previewFix = false
    /// Someone is pointing at a part of the email for an agent to fix.
    var fixing = false
    let canvas = CanvasController()
    var compare: CompareRequest?
    /// What each template is compared with, when someone chose. Same form as `CompareRequest`.
    var baselines: [String: String] = [:]
    /// Preheaders being tried out, by message.
    var trials: [String: String] = [:]
    /// The message whose tags are being edited.
    var tagging: String?

    /// Hides addresses, codes and content everywhere, for screen sharing.
    var privacy = false { didSet { if privacy != oldValue { toast = nil } } }
    var panel: MacPanel?
    var pop: MacPop?
    var toast: MacToast?
    /// The filter menu's choices, the smart folder card and the project editor.
    let inbox = InboxState()
    /// The message whose code was just copied, for the button's own feedback.
    var copied: String?

    var station: String?
    var template: String?
    var picks: [Int] = []

    /// Set by the window. Drives which columns fit.
    var width: CGFloat = 1124

    var tight: Bool { width < Look.tight }
    var wide: Bool { place != .mail || compare != nil }
    var showsInspector: Bool { (inspector != nil && !wide) || (place == .fleet && compare == nil && station != nil) }
    var showsSidebar: Bool { sidebar && !(tight && (showsInspector || compare?.mode == .side)) }
    var listWidth: CGFloat { tight ? Look.tightListWidth : Look.listWidth }
    /// Space left for the reader or a wide view.
    var mainWidth: CGFloat {
        width - (showsSidebar ? Look.sidebarWidth : 0) - (wide ? 0 : listWidth) - (showsInspector ? Look.inspectorWidth : 0)
    }
    /// List shortcuts pause while something is on top.
    var covered: Bool { panel != nil || pop != nil }

    func toggleSidebar() {
        if showsSidebar { sidebar = false; return }
        if tight {
            if compare?.mode == .side { compare?.mode = .slider }
            inspector = nil
            station = nil
        }
        sidebar = true
    }

    func go(_ place: MacPlace) {
        self.place = place
        compare = nil; template = nil; station = nil; pop = nil; panel = nil
    }

    func show(_ scope: MacScope) {
        place = .mail
        self.scope = scope
        compare = nil; pop = nil; panel = nil; search = ""
    }

    func open(_ id: String?) {
        place = .mail
        selection = id
        selected = id.map { [$0] } ?? []
        compare = nil; marks = []; finding = nil; change = nil; previewFix = false; fixing = false; copied = nil; pop = nil
        if case .quickLook = panel { panel = nil }
    }

    func inspect(_ pane: MacPane?) {
        inspector = pane
        marks = []; finding = nil; change = nil
    }

    func say(_ text: String, action: String = "Undo", undo: (@MainActor () -> Void)? = nil) {
        let next = MacToast(text: text, action: action, undo: undo)
        toast = next
        Task {
            try? await Task.sleep(for: .seconds(undo == nil ? 2.4 : 5.2))
            if toast?.id == next.id { toast = nil }
        }
    }

    /// Copies a value and shows it on the button, or in a toast elsewhere.
    func copyCode(_ code: String, from id: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        copied = id
        if place != .mail || selection != id { say(privacy ? "Newest code copied" : "\(Stacks.spaced(code)) copied") }
        Task {
            try? await Task.sleep(for: .seconds(1.8))
            if copied == id { copied = nil }
        }
    }

    private static func saved(_ key: String, _ fallback: Bool) -> Bool { UserDefaults.standard.object(forKey: "mac." + key) as? Bool ?? fallback }
    private static func save(_ key: String, _ value: Bool) { UserDefaults.standard.set(value, forKey: "mac." + key) }
}
#endif
