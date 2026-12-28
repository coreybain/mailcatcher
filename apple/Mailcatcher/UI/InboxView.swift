import SwiftUI

private enum Scope: Hashable {
    case inbox
    case project(String)
    case station(String)

    var title: String {
        switch self {
        case .inbox: "Inbox"
        case .project(let name), .station(let name): name
        }
    }

    func includes(_ item: Message, alias: (local: String, fleet: String)?) -> Bool {
        switch self {
        case .inbox: true
        case .project(let name): item.project == name
        case .station(let name):
            item.workstation == name || (name == alias?.fleet && item.workstation == alias?.local)
                || (name == alias?.local && item.workstation == alias?.fleet)
        }
    }
}

extension ProjectPreferences {
    func latestRun(in messages: [Message], alias: (local: String, fleet: String)?) -> Message? {
        messages.first { $0.hasRun && (workstation.isEmpty || Scope.station(workstation).includes($0, alias: alias)) }
    }
}

#if os(iOS)
private enum RunScope: Hashable {
    case all, ordinary, run(String, String)

    func includes(_ item: Message) -> Bool {
        switch self {
        case .all: true
        case .ordinary: !item.hasRun
        case .run(let station, let run): item.run == run && item.workstation == station
        }
    }
}

struct InboxView: View {
    @Environment(Mailbox.self) private var mailbox
    let showSettings: (SettingsPage) -> Void
    @Binding var focusSearch: Bool
    @FocusState private var isSearching: Bool
    @State private var scope: Scope? = .inbox
    @State private var run: RunScope = .all
    @State private var selection: String?
    @State private var search = ""
    @State private var tags = Set<String>()
    @State private var issuesOnly = false
    @State private var unreadOnly = false
    @State private var readingUnread: String?
    @State private var savedOnly = false
    @State private var workstation = ""
    @State private var environment = ""
    @State private var editingProject: String?
    @State private var opening = false
    @State private var alertFailure = false
    @State private var path: [String] = []

    private var active: Scope { scope ?? .inbox }
    private var scopeTitle: String {
        if case .project(let name) = active { return mailbox.projectTitle(name) }
        return active.title
    }

    private var scoped: [Message] {
        let alias = mailbox.stationAlias
        return mailbox.messages.filter { active.includes($0, alias: alias) }
    }
    private var visible: [Message] {
        let saved = mailbox.savedIDs
        let alias = mailbox.stationAlias
        return scoped.filter { item in
            run.includes(item) && item.matches(search, tags: tags, issuesOnly: issuesOnly)
                && (!unreadOnly || item.id == readingUnread || !mailbox.projectLibrary.readIDs.contains(item.id))
                && (!savedOnly || saved.contains(item.id))
                && (workstation.isEmpty || Scope.station(workstation).includes(item, alias: alias))
                && (environment.isEmpty || item.environmentLabel(mailbox.projectOptions?[item.project]) == environment)
        }
    }
    private var filtered: Bool {
        !tags.isEmpty || run != .all || issuesOnly || unreadOnly || savedOnly || !workstation.isEmpty || !environment.isEmpty
    }
    private var availableTags: [String] { Set(scoped.flatMap(\.labels)).union(tags).sorted() }
    private var runs: [Message] {
        var seen = Set<RunScope>()
        return scoped.filter { $0.hasRun && seen.insert(.run($0.workstation, $0.run)).inserted }
    }

    var body: some View {
        inbox
            .sheet(isPresented: Binding(get: { editingProject != nil }, set: { if !$0 { editingProject = nil } })) {
                ProjectEditor(mailbox: mailbox, project: editingProject ?? "") { saved in
                    scope = saved.map(Scope.project) ?? .inbox
                }
            }
            .onChange(of: mailbox.stations) {
                workstation = mailbox.stationTitle(workstation)
                if case .station(let name) = active, let alias = mailbox.stationAlias, name == alias.local {
                    scope = .station(alias.fleet)
                }
            }
            .onChange(of: mailbox.sidebarProjects) {
                if case .project(let name) = active, !mailbox.sidebarProjects.contains(name) { scope = .inbox }
            }
            .task(id: mailbox.canOpenAlerts) {
                guard mailbox.canOpenAlerts, let tap = mailbox.alerts.tap else { return }
                opening = true
                path = [tap.target.messageID]
                do {
                    let message = try await mailbox.openAlert(tap)
                    guard !Task.isCancelled, mailbox.alerts.tap == tap else { return }
                    selection = message.id
                } catch {
                    guard !Task.isCancelled, mailbox.alerts.tap == tap else { return }
                    alertFailure = true
                }
                opening = false
                mailbox.alerts.consumed(tap)
            }
    }

    private var unavailable: some View {
        ContentUnavailableView("Message unavailable", systemImage: "envelope.open",
            description: Text("The email may have expired, or its connection may be offline or unpaired."))
    }

    @ViewBuilder private var inbox: some View {
        NavigationStack(path: $path) {
            List {
                HStack {
                    projectPicker
                    Spacer()
                    newProjectButton.buttonStyle(.borderless)
                }
                .listRowSeparator(.hidden)
                .listRowInsets(.init(top: 0, leading: 22, bottom: 2, trailing: 16))
                editSendersButton
                statusLine
                filterSummary
                if visible.isEmpty { emptyList.listRowSeparator(.hidden) }
                ForEach(visible) { message in
                    NavigationLink(value: message.id) { MessageRow(message: message) }
                        .listRowInsets(.init(top: 14, leading: 22, bottom: 14, trailing: 16))
                }
            }
            .listStyle(.plain)
            .refreshable { await mailbox.refresh() }
            .searchable(text: $search, prompt: "Search mail")
            .navigationTitle("Inbox")
            .navigationDestination(for: String.self) { id in
                if opening {
                    ProgressView("Opening message…")
                } else if !alertFailure, let message = mailbox.messages.first(where: { $0.id == id }) {
                    MessageReader(summary: message).id(id)
                } else {
                    unavailable
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { filters }
                ToolbarItem(placement: .topBarTrailing) { deviceButton }
            }
        }
        .onChange(of: scope) { resetFilters() }
        .onChange(of: path) { if path.isEmpty { alertFailure = false } }
    }

    private func applyDefaults() {
        resetFilters()
        guard case .project(let name) = active else { return }
        let settings = mailbox.preferences(for: name)
        workstation = mailbox.stationTitle(settings.workstation)
        switch settings.view {
        case "unread": unreadOnly = true
        case "issues": issuesOnly = true
        case "latest":
            if let latest = settings.latestRun(in: scoped, alias: mailbox.stationAlias) {
                run = .run(latest.workstation, latest.run)
            }
        default: break
        }
    }

    private func resetFilters() {
        unreadOnly = false
        savedOnly = false
        environment = ""
        workstation = ""
        tags.removeAll()
        run = .all
        issuesOnly = false
        search = ""
    }

    private var newProjectButton: some View {
        Button {
            editingProject = ""
        } label: {
            Label("New project", systemImage: "plus")
        }
        .keyboardShortcut("n", modifiers: [.command, .shift])
    }

    @ViewBuilder private var editSendersButton: some View {
        if case .project(let name) = active, name != "Unsorted" {
            Button("Edit senders", systemImage: "person.2") { editingProject = name }
                .buttonStyle(.borderless)
        }
    }

    private var deviceButton: some View {
        Button { showSettings(mailbox.pending.isEmpty ? .general : .devices) } label: {
            Label("Devices", systemImage: "laptopcomputer.and.iphone")
        }
        .labelStyle(.iconOnly)
        .overlay(alignment: .topTrailing) {
            if !mailbox.pending.isEmpty { Circle().fill(.orange).frame(width: 8, height: 8) }
        }
        .accessibilityHint(mailbox.pending.isEmpty ? "Manage devices and connections" : "Pairing requests waiting for approval")
    }

    private var environmentNames: [String] {
        Set(scoped.compactMap { $0.environmentLabel(mailbox.projectOptions?[$0.project]) }).sorted()
    }

    private var filters: some View {
        Menu {
            Toggle("Only mail with issues", isOn: $issuesOnly)
            Menu("Run") {
                Picker("Run", selection: $run) {
                    Text("All mail").tag(RunScope.all)
                    Text("Ordinary mail").tag(RunScope.ordinary)
                    ForEach(runs) { message in
                        Text(message.origin).tag(RunScope.run(message.workstation, message.run))
                    }
                }
                .pickerStyle(.inline)
            }
            if !availableTags.isEmpty {
                Section("Match all selected tags") {
                    ForEach(availableTags, id: \.self) { label in
                        Toggle(label, isOn: Binding(
                            get: { tags.contains(label) },
                            set: { if $0 { tags.insert(label) } else { tags.remove(label) } }
                        ))
                    }
                }
            }
            Divider()
            Button("Clear Filters") { resetFilters() }.disabled(!filtered && search.isEmpty)
        } label: {
            Label("Filter inbox", systemImage: filtered ? "line.3.horizontal.decrease.circle.fill" : "slider.horizontal.3")
        }
        .labelStyle(.iconOnly)
        .menuIndicator(.hidden)
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Filter by run, issues and tags")
    }

    @ViewBuilder private var filterSummary: some View {
        if filtered {
            HStack {
                Text(summaryText).font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                Button("Clear") { resetFilters() }.buttonStyle(.borderless)
            }
            .accessibilityElement(children: .contain)
        }
    }

    private var summaryText: String {
        var names = tags.sorted()
        if issuesOnly { names.insert("Issues", at: 0) }
        if unreadOnly { names.append("Unread") }
        if savedOnly { names.append("Saved") }
        if !environment.isEmpty { names.append(environment) }
        if !workstation.isEmpty { names.append(workstation) }
        switch run {
        case .all: break
        case .ordinary: names.insert("Ordinary mail", at: 0)
        case .run(let station, let value): names.insert("\(station) · Run \(value)", at: 0)
        }
        return names.joined(separator: " · ")
    }

    private var connectionPage: SettingsPage {
        if mailbox.credentialError != nil { return .devices }
        let local = mailbox.nearby
        if local.error != nil || (local.status?.expiredUploads ?? 0) > 0 { return .local }
        if mailbox.fleet.error == nil && (local.status?.pending ?? 0) > 0 { return .local }
        return .devices
    }

    @ViewBuilder private var statusLine: some View {
        if !mailbox.pending.isEmpty {
            Button("Review pairing requests", systemImage: "person.badge.plus") { showSettings(.devices) }
                .buttonStyle(.borderless)
        }
        if mailbox.connectionIssue != nil || mailbox.partial {
            Button { showSettings(connectionPage) } label: {
                Label(mailbox.hasExpiredUploads ? "Mail expired before sync" : mailbox.connectionIssue == nil ? "Some mail may still be on a workstation" : "Check connection", systemImage: "exclamationmark.triangle")
                    .font(.subheadline).foregroundStyle(.orange)
            }.buttonStyle(.borderless)
        }
    }

    @ViewBuilder private var emptyList: some View {
        if mailbox.starting || !mailbox.started || (mailbox.refreshing && mailbox.messages.isEmpty && mailbox.fleet.lastRefresh == nil) {
            ProgressView().frame(maxWidth: .infinity)
        } else if !search.isEmpty || filtered {
            ContentUnavailableView {
                Label("No matches", systemImage: "magnifyingglass")
            } actions: {
                Button("Clear Filters") { resetFilters() }
            }
        } else if mailbox.relay == nil && mailbox.local == nil && mailbox.connectionIssue == nil {
            ContentUnavailableView {
                Label("Connect your fleet", systemImage: "laptopcomputer.and.iphone")
            } description: {
                Text("Sign in with Webbuildr to read mail from your workstations.")
            } actions: {
                Button("Connect Fleet") { showSettings(.devices) }.buttonStyle(.borderedProminent)
            }
        } else if mailbox.connectionIssue != nil {
            ContentUnavailableView {
                Label("Couldn’t refresh", systemImage: "wifi.exclamationmark")
            } actions: {
                Button("Connection Settings") { showSettings(connectionPage) }
            }
        } else {
            ContentUnavailableView("No mail yet", systemImage: "tray", description: Text("New captures will appear here."))
        }
    }

    private var projectPicker: some View {
        Menu {
            Picker("Inbox", selection: $scope) {
                Text("All projects").tag(Optional(Scope.inbox))
                Section("Projects") {
                    ForEach(mailbox.sidebarProjects, id: \.self) { name in
                        Text(mailbox.projectTitle(name)).tag(Optional(Scope.project(name)))
                    }
                }
                Section("Workstations") {
                    ForEach(mailbox.stations, id: \.self) { name in
                        Text(name).tag(Optional(Scope.station(name)))
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(active == .inbox ? "All projects" : scopeTitle)
                Image(systemName: "chevron.down").font(.footnote.weight(.semibold))
            }.font(.headline)
        }
        .buttonStyle(.borderless)
    }
}
#endif
