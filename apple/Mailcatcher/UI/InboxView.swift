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

    func includes(_ item: Message) -> Bool {
        switch self {
        case .inbox: true
        case .project(let name): item.project == name
        case .station(let name): item.workstation == name
        }
    }
}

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
    @Binding var settings: Bool
    @Binding var focusSearch: Bool
    @FocusState private var isSearching: Bool
    @State private var scope: Scope? = .inbox
    @State private var run: RunScope = .all
    @State private var selection: String?
    @State private var search = ""
    @State private var tags = Set<String>()
    @State private var issuesOnly = false
    @State private var opening = false
    @State private var alertFailure = false
    #if os(iOS)
    @State private var path: [String] = []
    #endif

    private var active: Scope { scope ?? .inbox }
    private var scoped: [Message] { mailbox.messages.filter { active.includes($0) } }
    private var visible: [Message] {
        scoped.filter { run.includes($0) && $0.matches(search, tags: tags, issuesOnly: issuesOnly) }
    }
    private var filtered: Bool { !tags.isEmpty || run != .all || issuesOnly }
    private var availableTags: [String] { Set(scoped.flatMap(\.labels)).union(tags).sorted() }
    private var runs: [Message] {
        var seen = Set<RunScope>()
        return scoped.filter { $0.hasRun && seen.insert(.run($0.workstation, $0.run)).inserted }
    }

    var body: some View {
        inbox
            .task(id: mailbox.canOpenAlerts) {
                guard mailbox.canOpenAlerts, let tap = mailbox.alerts.tap else { return }
                settings = false
                opening = true
                #if os(iOS)
                path = [tap.target.messageID]
                #endif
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
        #if os(macOS)
        NavigationSplitView {
            sidebar.navigationSplitViewColumnWidth(min: 170, ideal: 210, max: 290)
        } content: {
            messageColumn.navigationSplitViewColumnWidth(min: 278, ideal: 300, max: 430)
        } detail: {
            if opening || mailbox.alerts.tap != nil {
                ProgressView("Opening message…")
            } else if let selection, let message = mailbox.messages.first(where: { $0.id == selection }) {
                MessageReader(summary: message).id(selection)
            } else if alertFailure {
                unavailable
            } else {
                emptyReader
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: scope) { resetFilters() }
        .onChange(of: visible.map(\.id), initial: true) { _, ids in
            guard mailbox.alerts.tap == nil, !opening, !alertFailure else { return }
            if selection == nil || !ids.contains(selection ?? "") {
                // An arrival must not reveal mail in an unattended window.
                selection = mailbox.alerts.enabled || !mailbox.watched.isEmpty ? nil : ids.first
            }
        }
        .onChange(of: selection) { if selection != nil { alertFailure = false } }
        .onChange(of: focusSearch) { _, request in
            if request { isSearching = true; focusSearch = false }
        }
        #else
        NavigationStack(path: $path) {
            List {
                projectPicker
                    .listRowSeparator(.hidden)
                    .listRowInsets(.init(top: 0, leading: 22, bottom: 2, trailing: 16))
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
        #endif
    }

    private func resetFilters() {
        tags.removeAll()
        run = .all
        issuesOnly = false
        search = ""
    }

    private var deviceButton: some View {
        Button { settings = true } label: {
            #if os(macOS)
            Label("Settings", systemImage: "gearshape")
            #else
            Label("Devices", systemImage: "laptopcomputer.and.iphone")
            #endif
        }
        .labelStyle(.iconOnly)
        .overlay(alignment: .topTrailing) {
            if !mailbox.pending.isEmpty { Circle().fill(.orange).frame(width: 8, height: 8) }
        }
        .accessibilityHint(mailbox.pending.isEmpty ? "Manage devices and connections" : "Pairing requests waiting for approval")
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
        switch run {
        case .all: break
        case .ordinary: names.insert("Ordinary mail", at: 0)
        case .run(let station, let value): names.insert("\(station) · Run \(value)", at: 0)
        }
        return names.joined(separator: " · ")
    }

    @ViewBuilder private var statusLine: some View {
        if !mailbox.pending.isEmpty {
            Button("Review pairing requests", systemImage: "person.badge.plus") { settings = true }
                .buttonStyle(.borderless)
        }
        if mailbox.connectionIssue != nil || mailbox.partial {
            Button { settings = true } label: {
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
                Text("Pair with your relay to read recent mail from your workstations.")
            } actions: {
                Button("Connect to Relay") { settings = true }.buttonStyle(.borderedProminent)
            }
        } else if mailbox.connectionIssue != nil {
            ContentUnavailableView {
                Label("Couldn’t refresh", systemImage: "wifi.exclamationmark")
            } actions: {
                Button("Connection Settings") { settings = true }
            }
        } else {
            ContentUnavailableView("No mail yet", systemImage: "tray", description: Text("New captures will appear here."))
        }
    }

    #if os(macOS)
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 48, height: 48)
                    .accessibilityHidden(true)
                Text("Mailcatcher").font(.title2.bold())
            }
            .padding(.horizontal, 10).padding(.top, 8)
            List(selection: $scope) {
                Label("Inbox", systemImage: "tray")
                    .badge(mailbox.messages.count).tag(Scope.inbox)
                if !mailbox.projects.isEmpty {
                    Section("Projects") {
                        ForEach(mailbox.projects, id: \.self) { project in
                            Label { Text(project) } icon: { ProjectIcon(name: project) }.tag(Scope.project(project))
                        }
                    }
                }
                if !mailbox.stations.isEmpty {
                    Section("Workstations") {
                        ForEach(mailbox.stations, id: \.self) { name in
                            HStack {
                                Label(name, systemImage: stationGlyph(name))
                                Spacer()
                                AvailabilityDot(active: mailbox.online(name))
                            }.tag(Scope.station(name))
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .font(.body)
            .controlSize(.large)
            VStack(alignment: .leading, spacing: 4) {
                SidebarUpdate()
                HStack(spacing: 9) {
                    deviceButton.buttonStyle(.plain).font(.title2)
                    Divider().frame(height: 22)
                    AvailabilityDot(active: mailbox.listening)
                    Text(mailbox.listening ? "Listening on 1025" : mailbox.starting ? "Starting…" : "Listener offline")
                        .font(.callout).lineLimit(1).minimumScaleFactor(0.8)
                }.padding(.horizontal, 14)
            }.padding(.bottom, 5)
        }
    }

    private var messageColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(active.title).font(.largeTitle.bold()).lineLimit(1)
                    Spacer()
                    filters.font(.title3)
                }
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search", text: $search).font(.title3).textFieldStyle(.plain).focused($isSearching)
                    if !search.isEmpty {
                        Button("Clear search", systemImage: "xmark.circle.fill") { search = "" }
                            .buttonStyle(.plain).labelStyle(.iconOnly).foregroundStyle(.secondary)
                    }
                }
                .padding(8)
                .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).stroke(.separator.opacity(0.4)) }
                statusLine
                filterSummary
            }.padding(14)
            if visible.isEmpty { emptyList.frame(maxWidth: .infinity, maxHeight: .infinity) }
            else {
                List(visible, selection: $selection) { item in
                    MessageRow(message: item)
                        .padding(.vertical, 9).padding(.horizontal, 5)
                        .tag(item.id)
                }
                .listStyle(.inset)
            }
        }
    }

    private var emptyReader: some View {
        ContentUnavailableView {
            Label(mailbox.messages.isEmpty ? "Catch your first email" : "Select a message", systemImage: "envelope.open")
        } description: {
            if mailbox.messages.isEmpty && mailbox.listening {
                Text("Set your development server’s SMTP host to 127.0.0.1 and port to 1025. You can leave authentication and TLS off.")
                    .textSelection(.enabled)
            } else if let issue = mailbox.connectionIssue {
                Text(issue)
            }
        } actions: {
            if mailbox.messages.isEmpty {
                Button(mailbox.relay == nil ? "Connect a Relay…" : "Manage Devices…") { settings = true }
            }
        }
    }
    #else
    private var projectPicker: some View {
        Menu {
            Picker("Inbox", selection: $scope) {
                Text("All projects").tag(Optional(Scope.inbox))
                Section("Projects") {
                    ForEach(mailbox.projects, id: \.self) { name in
                        Text(name).tag(Optional(Scope.project(name)))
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
                Text(active == .inbox ? "All projects" : active.title)
                Image(systemName: "chevron.down").font(.footnote.weight(.semibold))
            }.font(.headline)
        }
        .buttonStyle(.borderless)
    }
    #endif
}
