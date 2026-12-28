#if os(macOS)
import SwiftUI

extension MacData {
    /// The one answer to where an email came from. Lists, the reader, smart
    /// folders and fix requests all ask here.
    func environment(of message: Message) -> MailEnvironment {
        .of(message, options: mailbox?.projectOptions?[message.project], correction: correction(for: message),
            project: mailbox?.projectTitle(message.project), station: mailbox?.stationTitle(message.workstation))
    }

    func color(of environment: String) -> Color {
        library.items.environments?["colors"]?[environment].flatMap(Look.hex) ?? Look.hex(MailEnvironment.color(environment)) ?? Look.muted
    }

    func colorCode(of environment: String) -> String {
        library.items.environments?["colors"]?[environment] ?? MailEnvironment.color(environment)
    }

    func correction(for message: Message) -> String? { library.items.environments?[MailEnvironment.key(message)]?["environment"] }

    /// Nil goes back to the suggestion.
    func correct(_ message: Message, to environment: String?) async throws {
        let key = MailEnvironment.key(message)
        try await save("environments", key, environment.map { ["environment": $0] }, previous: library.items.environments?[key])
    }

    func setColor(_ code: String, for environment: String) async throws {
        let old = library.items.environments?["colors"]
        var next = old ?? [:]
        next[environment] = code == MailEnvironment.color(environment) ? nil : code
        try await save("environments", "colors", next.isEmpty ? nil : next, previous: old)
    }

    /// Names someone confirmed, by message and by design. A suggested name can
    /// repeat a subject, so it never counts.
    var templateNames: [String: String] {
        var names = [String: String]()
        for template in templates where !template.suggested {
            for version in template.versions where version.excluded != true {
                names[version.messageId] = template.name
                if let layout = version.layout, !layout.isEmpty { names[template.project + "\n" + layout] = template.name }
            }
        }
        return names
    }
}

/// One command, wherever it is offered.
struct InboxCommand: Identifiable {
    let title: String
    let symbol: String
    var keys = ""
    /// Shown before someone types. The rest only answer to a search.
    var listed = true
    let run: @MainActor () -> Void
    var id: String { title }
}

/// Everything the list, the menus, ⌘K and the menu bar can do with mail.
@MainActor
struct InboxActions {
    let state: MacState
    let data: MacData
    let personal: MacPersonal
    let commands: ProjectCommands
    let mailbox: Mailbox

    init(state: MacState, data: MacData, personal: MacPersonal, commands: ProjectCommands, mailbox: Mailbox) {
        self.state = state; self.data = data; self.personal = personal; self.commands = commands; self.mailbox = mailbox
    }
    init(_ model: MacModel, _ mailbox: Mailbox) {
        self.init(state: model.state, data: model.data, personal: model.personal, commands: model.commands, mailbox: mailbox)
    }

    // MARK: What is on screen

    var context: InboxContext {
        InboxContext(options: mailbox.projectOptions ?? [:], corrections: (data.library.items.environments ?? [:]).compactMapValues { $0["environment"] },
                     alias: mailbox.stationAlias, starred: Set(personal.stars.keys), saved: mailbox.savedIDs, read: mailbox.projectLibrary.readIDs,
                     templates: data.templateNames, knowsActions: data.supports("actions"))
    }
    var all: [Message] {
        let leaving = state.inbox.leaving
        return leaving.isEmpty ? mailbox.messages : mailbox.messages.filter { !leaving.contains($0.id) }
    }
    func messages(in scope: MacScope) -> [Message] {
        let context = context, folders = personal.folders
        return all.filter { InboxRules.includes($0, in: scope, folders: folders, context) }
    }
    var visible: [Message] {
        let context = context
        return messages(in: state.scope).filter { message in
            // The open email stays until the reader moves on.
            (!state.unreadOnly || message.id == state.selection || !context.read.contains(message.id))
                && (!state.issuesOnly || !message.issues.isEmpty)
                && InboxRules.matches(message, state.inbox.filters, context) && InboxRules.contains(message, state.search, context)
        }
    }
    /// The email in the reader, when the reader is showing.
    var open: Message? {
        guard state.place == .mail, state.compare == nil, let id = state.selection else { return nil }
        return all.first { $0.id == id }
    }
    var newestCode: Message? { all.first { $0.action?.code != nil } }
    var filtering: Bool { state.inbox.filters.active || state.unreadOnly || state.issuesOnly }
    var projects: [String] {
        let list = mailbox.sidebarProjects
        guard !mailbox.preferences(for: "Unsorted").pinned else { return list }
        return list.filter { $0 != "Unsorted" } + list.filter { $0 == "Unsorted" }
    }

    func subject(_ message: Message) -> String {
        guard state.privacy else { return message.title }
        let titles = message.project == "Unsorted" ? projects.filter { $0 != "Unsorted" }.map(mailbox.projectTitle) : [mailbox.projectTitle(message.project)]
        return Privacy.subject(message, hidden: true, template: InboxContext(templates: data.templateNames).template(message), projects: titles)
    }

    /// Today shows a time. Anything older needs its day more.
    static func when(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(.dateTime.day().month(.abbreviated))
    }

    // MARK: Moving around

    /// Opens an email from outside the list, widening the list if it has to.
    func reveal(_ id: String) {
        if state.place != .mail || !visible.contains(where: { $0.id == id }) {
            if state.scope != .inbox || !state.search.isEmpty || filtering { clearFilters() }
            state.show(.inbox)
            state.inbox.place = .inbox
        }
        state.open(id)
    }

    func clearFilters() {
        state.inbox.filters = InboxFilters()
        state.unreadOnly = false
        state.issuesOnly = false
        state.search = ""
    }

    /// Runs when the place changes, not when coming back to the same one.
    func enter(_ scope: MacScope) {
        guard state.inbox.place != scope else { return }
        let first = state.inbox.place == nil
        state.inbox.place = scope
        // `show` already cleared the words. Keep any typed since.
        let search = state.search
        clearFilters()
        state.search = search
        if case .project(let name) = scope {
            let settings = mailbox.preferences(for: name)
            state.inbox.filters.station = mailbox.stationTitle(settings.workstation)
            switch settings.view {
            case "unread": state.unreadOnly = true
            case "issues": state.issuesOnly = true
            case "latest":
                if let latest = settings.latestRun(in: messages(in: scope), alias: mailbox.stationAlias) {
                    state.inbox.filters.run = .test(station: latest.workstation, id: latest.run)
                }
            default: break
            }
        }
        if !first || state.selection == nil { selectFirst() }
    }

    /// Never opens mail by itself where it could be read by accident. An empty
    /// place leaves the open email alone.
    func selectFirst() {
        let list = visible
        guard let first = list.first, !list.contains(where: { $0.id == state.selection }) else { return }
        state.open(state.unreadOnly || mailbox.alerts.enabled || !mailbox.watched.isEmpty ? nil : first.id)
    }

    // MARK: One email

    func markRead(_ ids: Set<String>, _ read: Bool) { mailbox.projectLibrary.mark(Array(ids), read: read) }

    func copyNewestCode() {
        guard let message = newestCode, let code = message.action?.code else { return }
        state.copyCode(code, from: message.id)
    }

    func star(_ message: Message) {
        if state.selection != message.id || state.place != .mail { state.open(message.id) }
        if personal.stars[message.id] == nil { personal.stars[message.id] = Star() }
        state.pop = .star
    }

    func saveExample(_ message: Message, _ on: Bool) {
        commands.perform("Updating example…") {
            try await mailbox.projectAction(on ? .save : .unsave, name: message.project, ids: [message.id])
            state.say(on ? "Saved as example" : "Removed from saved examples")
        }
    }

    func trash(_ ids: Set<String>) {
        let going = all.filter { ids.contains($0.id) }
        guard !going.isEmpty else { return }
        guard mailbox.projectOptions != nil else { return state.say("Update the relay to move mail to Trash") }
        // The service keeps saved examples, so say so instead of pretending.
        let kept = mailbox.savedIDs
        guard going.contains(where: { !kept.contains($0.id) }) else { return state.say("Saved examples stay until you remove them") }
        if let open = state.selection, ids.contains(open) {
            let list = visible, at = list.firstIndex { $0.id == open } ?? 0
            let next = list[at...].first { !ids.contains($0.id) } ?? list[..<at].last { !ids.contains($0.id) }
            state.open(next?.id)
        }
        state.selected.subtract(ids)
        state.inbox.leaving.formUnion(ids)
        Task {
            defer { state.inbox.leaving.subtract(ids) }
            var moved = [String: [String]](), problem: String?
            for (project, list) in Dictionary(grouping: going, by: \.project) {
                do {
                    let done = try await mailbox.projectAction(.trash, name: project, ids: list.map(\.id))
                    if !done.isEmpty { moved[project] = done }
                } catch { problem = error.localizedDescription }
            }
            let count = moved.values.reduce(0) { $0 + $1.count }
            guard count > 0 else { return state.say(problem ?? "This email is only on this Mac. Try again after it uploads") }
            state.say(problem ?? (count == 1 ? "Moved to Trash" : "\(count) emails moved to Trash")) { restore(moved) }
        }
    }

    private func restore(_ moved: [String: [String]]) {
        Task {
            do {
                for (project, ids) in moved { try await mailbox.projectAction(.restore, name: project, ids: ids) }
                if let id = moved.values.first?.first, moved.count == 1, moved.values.first?.count == 1 { state.open(id) }
            } catch { state.say(error.localizedDescription) }
        }
    }

    /// The version before this email's, when its template has one.
    func previous(_ message: Message?) -> CompareRequest? {
        guard let message, data.supports("templates"), let template = data.template(for: message), !template.suggested else { return nil }
        let history = template.history, own = history.first { $0.messageId == message.id } ?? history.first
        guard let own, let before = history.first(where: { $0.number < own.number }) else { return nil }
        return CompareRequest(before: MacData.source(template, before.number), after: message.id, title: template.name, template: template.id)
    }

    func compare(_ message: Message) {
        guard let request = previous(message) else { return }
        if state.selection != message.id { state.open(message.id) }
        state.place = .mail
        state.panel = nil; state.pop = nil
        state.compare = request
    }

    func test(_ message: Message) {
        if state.selection != message.id || state.place != .mail { state.open(message.id) }
        state.pop = nil
        state.panel = .test(message.id)
    }

    func viewAsPhone() {
        state.panel = nil
        state.format = .preview
        state.view.on = true; state.view.inbox = false; state.view.width = nil; state.view.device = .phone
    }

    func toggleViewAs() { state.view = ViewAs(on: !state.view.on) }

    func files(_ message: Message) {
        if !InboxRules.files(message).isEmpty { state.panel = .quickLook(file: 0, page: 0) }
    }

    // MARK: Everything else

    func newFolder(_ folder: SmartFolder = SmartFolder()) {
        // The card hangs from the sidebar, so that has to be there.
        if !state.showsSidebar { state.toggleSidebar() }
        state.panel = nil
        state.inbox.draft = folder
        state.pop = .folder
    }

    func saveSearch() {
        let words = state.search.trimmingCharacters(in: .whitespaces)
        let folder = InboxRules.folder(name: words.isEmpty ? "Filtered mail" : words, search: words, scope: state.scope, filters: state.inbox.filters,
                                       unread: state.unreadOnly, issues: state.issuesOnly, folders: personal.folders)
        personal.folders.append(folder)
        state.show(.folder(folder.id))
        state.inbox.gained = .folder(folder.id)
        state.say("Smart folder saved")
    }

    var simulates: Bool { mailbox.nearby.status?.supports("simulate") == true }
    /// Hides a page only once a service has said it can't fill it.
    func offers(_ place: MacPlace) -> Bool {
        guard data.status != nil else { return true }
        switch place {
        case .mail, .fleet: return true
        case .journeys: return data.supports("library") && data.supports("templates")
        case .templates: return data.supports("templates")
        }
    }

    func simulate() {
        if !state.showsSidebar { state.toggleSidebar() }
        state.panel = nil
        state.pop = .listener
    }

    /// What ⌘K offers, in the mock-up's order. Each one applies right now.
    var palette: [InboxCommand] {
        let message = open
        var list = [InboxCommand]()
        if let message, let code = message.action?.code {
            list.append(.init(title: "Copy Code from This Email", symbol: "doc.on.doc", keys: "⇧⌘C") { state.copyCode(code, from: message.id) })
        }
        if newestCode != nil { list.append(.init(title: "Copy Newest Code", symbol: "doc.on.doc", keys: "⌥⇧⌘C", run: copyNewestCode)) }
        if let message {
            list.append(.init(title: "View As Phone", symbol: "iphone", keys: "⌥⌘P", run: viewAsPhone))
            list.append(.init(title: "Create Test from This Email…", symbol: "flask", keys: "⌥⌘T") { test(message) })
            if previous(message) != nil { list.append(.init(title: "Compare with Previous Version", symbol: "circle.lefthalf.filled", keys: "⌥⌘D") { compare(message) }) }
        }
        if MacAgents.shared.available(data) {
            if let message { list.append(.init(title: "Fix with an Agent", symbol: "hand.point.up.left", keys: "⇧⌘E") { MacAgents.shared.begin(message, state) }) }
            list.append(.init(title: "Fix Requests…", symbol: "hand.point.up.left", listed: false) { state.panel = .fixes })
        }
        list.append(.init(title: state.privacy ? "Turn Off Privacy Mode" : "Turn On Privacy Mode", symbol: "eye.slash", keys: "⇧⌘H") { state.privacy.toggle() })
        if simulates { list.append(.init(title: "Simulate Delivery Problems…", symbol: "bolt", run: simulate)) }
        list.append(.init(title: "Find Missing Email…", symbol: "point.bottomleft.forward.to.point.topright.scurvepath", keys: "⌥⌘F") { state.panel = .trace("") })
        list.append(.init(title: "Go to Fleet", symbol: "point.3.connected.trianglepath.dotted", keys: "⌘4") { state.go(.fleet) })
        // The rest answer when someone types for them.
        if let message {
            list.append(.init(title: "Star This Email…", symbol: "star", keys: "⌘L", listed: false) { star(message) })
            list.append(.init(title: "Mark This Email as Unread", symbol: "envelope.badge", keys: "⇧⌘U", listed: false) { markRead([message.id], false) })
            list.append(.init(title: "Move This Email to Trash", symbol: "trash", keys: "", listed: false) { trash([message.id]) })
        }
        list.append(.init(title: "Go to Inbox", symbol: "tray", keys: "⌘1", listed: false) { state.show(.inbox) })
        if offers(.journeys) { list.append(.init(title: "Go to Journeys", symbol: "point.bottomleft.forward.to.point.topright.scurvepath", keys: "⌘2", listed: false) { state.go(.journeys) }) }
        if offers(.templates) { list.append(.init(title: "Go to Templates", symbol: "square.3.layers.3d", keys: "⌘3", listed: false) { state.go(.templates) }) }
        list.append(.init(title: "New Smart Folder…", symbol: "folder.badge.plus", keys: "⌥⌘N", listed: false) { newFolder() })
        list.append(.init(title: "New Project…", symbol: "plus", keys: "⇧⌘N", listed: false) { state.inbox.project = ProjectEdit() })
        list.append(.init(title: "Refresh", symbol: "arrow.clockwise", keys: "⌘R", listed: false) { Task { await mailbox.refresh() } })
        return list
    }
}

/// `@Inbox private var inbox` gives a view the actions for its environment.
@MainActor @propertyWrapper
struct Inbox: DynamicProperty {
    @Environment(MacState.self) private var state
    @Environment(MacData.self) private var data
    @Environment(MacPersonal.self) private var personal
    @Environment(ProjectCommands.self) private var commands
    @Environment(Mailbox.self) private var mailbox
    var wrappedValue: InboxActions { InboxActions(state: state, data: data, personal: personal, commands: commands, mailbox: mailbox) }
}

/// The project editor, its alerts and its results. Lives on the window, because
/// menus can ask for them while the sidebar and the list are hidden.
struct InboxSheets: ViewModifier {
    @Inbox private var inbox

    func body(content: Content) -> some View {
        @Bindable var ui = inbox.state.inbox
        @Bindable var commands = inbox.commands
        let mailbox = inbox.mailbox, state = inbox.state
        content
            .sheet(item: $ui.project) { edit in
                MacProjectEditor(mailbox: mailbox, project: edit.name, tab: edit.tab) { saved in
                    if let saved, mailbox.projectOptions?[saved]?.archived != true { state.show(.project(saved)) }
                    else if state.scope == .project(edit.name) { state.show(.inbox) }
                }
            }
            .onChange(of: commands.feedback) { _, text in
                guard let text else { return }
                if let batch = commands.undo { state.say(text) { commands.apply(batch, mailbox: mailbox, restore: true) } }
                else if !commands.undoRead.isEmpty { let ids = commands.undoRead; state.say(text) { mailbox.projectLibrary.mark(ids, read: false) } }
                else { state.say(text) }
                commands.feedback = nil
            }
            .onChange(of: commands.receipt?.undo) {
                guard let receipt = commands.receipt else { return }
                state.say(receipt.summary + (receipt.future ? ", and future ones will follow" : "")) { commands.undoAssignment(receipt, mailbox: mailbox) }
            }
            .onChange(of: mailbox.relay ?? mailbox.local) {
                commands.undo = nil; commands.undoRead = []; commands.confirmation = nil
                commands.resetAssignments()
                state.toast = nil
            }
            .onChange(of: mailbox.sidebarProjects) { _, names in
                if case .project(let name) = state.scope, !names.contains(name) { state.scope = .inbox }
            }
            .onChange(of: mailbox.stations) {
                ui.filters.station = mailbox.stationTitle(ui.filters.station)
                if case .station(let name) = state.scope, let alias = mailbox.stationAlias, name == alias.local { state.scope = .station(alias.fleet) }
            }
            .alert("Project action failed", isPresented: Binding(get: { commands.error != nil }, set: { if !$0 { commands.error = nil } })) {
                Button("OK") {}
            } message: { Text(commands.error ?? "") }
            .alert("Move \(commands.confirmation?.ids.count ?? 0) messages to Trash?",
                   isPresented: Binding(get: { commands.confirmation != nil }, set: { if !$0 { commands.confirmation = nil } }), presenting: commands.confirmation) { batch in
                Button("Move to Trash", role: .destructive) { commands.apply(batch, mailbox: mailbox, restore: false) }
                Button("Cancel", role: .cancel) {}
            } message: { batch in
                let audience = mailbox.relay == nil ? "on this listener" : "for everyone on this relay"
                let skipped = batch.skipped == 0 ? "" : " Mail only on this Mac stays here (\(batch.skipped))."
                Text("This clears \(mailbox.projectTitle(batch.name)) \(audience), including messages outside your filters. Saved examples, rules and new arrivals stay.\(skipped) You can undo, or restore them later in Settings.")
            }
    }
}
#endif
