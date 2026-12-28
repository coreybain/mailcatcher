#if os(macOS)
import SwiftUI

struct MacCommands: Commands {
    let model: MacModel
    let mailbox: Mailbox

    var body: some Commands {
        CommandGroup(replacing: .newItem) { items(.file) }
        CommandGroup(after: .pasteboard) { items(.edit) }
        CommandGroup(replacing: .toolbar) {}
        CommandGroup(replacing: .sidebar) { items(.view) }
        CommandMenu("Message") { items(.message) }
        CommandGroup(before: .windowList) { items(.window) }
        CommandGroup(replacing: .help) { items(.help) }
    }

    private func items(_ menu: MenuItems.Menu) -> MenuItems { MenuItems(menu: menu, model: model, mailbox: mailbox) }
}

/// A view, not `Commands`, because only views follow the model as it changes.
/// Without that, items keep the state they had when the app opened.
private struct MenuItems: View {
    enum Menu { case file, edit, view, message, window, help }
    let menu: Menu
    let model: MacModel
    let mailbox: Mailbox
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.mailList) private var listFocused

    private var state: MacState { model.state }
    private var inbox: InboxActions { InboxActions(model, mailbox) }
    /// Something on top of the window owns the keyboard until it closes.
    private var busy: Bool { state.panel != nil || state.inbox.project != nil }

    var body: some View {
        switch menu {
        case .file: file
        case .edit: edit
        case .view: view
        case .message: message
        case .window: window
        case .help: help
        }
    }

    @ViewBuilder private var file: some View {
        Button("New Smart Folder…") { go { inbox.newFolder() } }.keyboardShortcut("n", modifiers: [.command, .option]).disabled(busy)
        Button("New Project…") { go { state.inbox.project = ProjectEdit() } }.keyboardShortcut("n", modifiers: [.command, .shift]).disabled(busy)
        Divider()
        Button("Update Workstations…") { go { state.go(.fleet); state.panel = .update } }.disabled(busy || mailbox.relay == nil)
    }

    @ViewBuilder private var edit: some View {
        let editing = state.inbox.project != nil
        Divider()
        Button("Find in List") { go { state.place = .mail; state.compare = nil; state.inbox.finding = true } }.keyboardShortcut("f", modifiers: .command).disabled(busy)
        // These two switch between each other, so they stay on.
        Button("Search All Mail…") { go { search(commands: false) } }.keyboardShortcut("k", modifiers: .command).disabled(editing)
        Button("Run a Command…") { go { search(commands: true) } }.keyboardShortcut("k", modifiers: [.command, .shift]).disabled(editing)
        Button("Find Missing Email…") { go { state.pop = nil; state.panel = .trace("") } }.keyboardShortcut("f", modifiers: [.command, .option]).disabled(busy)
    }

    @ViewBuilder private var view: some View {
        @Bindable var state = model.state
        let off = busy || inbox.open == nil
        Toggle("Stack Similar Mail", isOn: $state.stacking)
        Toggle("Environment Colours", isOn: $state.environmentColors)
        Toggle("Privacy Mode", isOn: $state.privacy).keyboardShortcut("h", modifiers: [.command, .shift])
        Divider()
        Button(state.view.on ? "Hide View As" : "View As") { inbox.toggleViewAs() }.keyboardShortcut("v", modifiers: [.command, .option]).disabled(off)
        Button("View As Phone") { inbox.viewAsPhone() }.keyboardShortcut("p", modifiers: [.command, .option]).disabled(off)
        Button(state.inspector == nil ? "Show Inspector" : "Hide Inspector") { state.inspect(state.inspector == nil ? .checks : nil) }
            .keyboardShortcut("i", modifiers: [.command, .option]).disabled(off)
        Button(state.showsSidebar ? "Hide Sidebar" : "Show Sidebar") { state.toggleSidebar() }.keyboardShortcut("s", modifiers: [.command, .control])
        Divider()
        Button("Refresh") { Task { await mailbox.refresh() } }.keyboardShortcut("r", modifiers: .command)
        Divider()
    }

    @ViewBuilder private var message: some View {
        let open = inbox.open, off = busy || open == nil
        if let open, let code = open.action?.code {
            Button("Copy Code") { state.copyCode(code, from: open.id) }.keyboardShortcut("c", modifiers: [.command, .shift])
        }
        Button("Copy Newest Code") { inbox.copyNewestCode() }.keyboardShortcut("c", modifiers: [.command, .shift, .option]).disabled(inbox.newestCode == nil)
        Button("Star…") { if let open { inbox.star(open) } }.keyboardShortcut("l", modifiers: .command).disabled(off)
        Button("Mark as Unread") { if let open { inbox.markRead([open.id], false) } }.keyboardShortcut("u", modifiers: [.command, .shift]).disabled(off)
        Button("Compare with Previous") { if let open { inbox.compare(open) } }.keyboardShortcut("d", modifiers: [.command, .option]).disabled(busy || inbox.previous(open) == nil)
        Button("Create Test from Email…") { if let open { inbox.test(open) } }.keyboardShortcut("t", modifiers: [.command, .option]).disabled(off)
        MacFixCommands(model: model, mailbox: mailbox).disabled(busy)
        Divider()
        // A bare Delete in a menu would take the key from every text field, so
        // it is only there while the list itself has the keyboard.
        Button("Move to Trash") { if let open { inbox.trash(state.selected.contains(open.id) ? state.selected : [open.id]) } }
            .keyboardShortcut(listFocused == true ? KeyboardShortcut(.delete, modifiers: []) : nil).disabled(off || mailbox.projectOptions == nil)
    }

    @ViewBuilder private var window: some View {
        Button("Inbox") { go { state.show(.inbox) } }.keyboardShortcut("1", modifiers: .command).disabled(busy)
        Button("Journeys") { go { state.go(.journeys) } }.keyboardShortcut("2", modifiers: .command).disabled(busy || !inbox.offers(.journeys))
        Button("Templates") { go { state.go(.templates) } }.keyboardShortcut("3", modifiers: .command).disabled(busy || !inbox.offers(.templates))
        Button("Fleet") { go { state.go(.fleet) } }.keyboardShortcut("4", modifiers: .command).disabled(busy)
        Divider()
    }

    @ViewBuilder private var help: some View {
        Button("Simulate Delivery Problems…") { go { inbox.simulate() } }.disabled(busy || !inbox.simulates)
        Link("Mailcatcher Help", destination: URL(string: "https://github.com/coreybain/mailcatcher#readme")!)
    }

    private func search(commands: Bool) { state.pop = nil; state.panel = .search(commands: commands) }

    /// Someone can close the window and keep the menus.
    private func go(_ action: () -> Void) {
        if !NSApp.windows.contains(where: { $0.isVisible && $0.identifier?.rawValue.hasPrefix("main") == true }) { openWindow(id: "main") }
        action()
    }
}
#endif
