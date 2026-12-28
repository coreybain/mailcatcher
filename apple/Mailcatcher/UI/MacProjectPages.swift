#if os(macOS)
import SwiftUI
import UniformTypeIdentifiers

// MARK: Appearance

struct ProjectAppearancePage: View {
    @Bindable var draft: ProjectDraft
    let focus: FocusState<ProjectField?>.Binding
    @State private var choosingImage = false
    @State private var choosingSymbol = false
    @State private var dropping = false
    @State private var importing: Task<Void, Never>?
    @State private var imageError: String?

    private static let palette = [
        ("Blue", "#1277e9"), ("Indigo", "#615bd7"), ("Purple", "#a448c4"), ("Pink", "#d83476"),
        ("Orange", "#e2791b"), ("Green", "#169854"), ("Teal", "#008d93"), ("Grey", "#777b84")
    ]

    var body: some View {
        Form {
            ProjectSupportNotice(draft: draft)
            Section {
                identity
                if draft.isNew {
                    TextField("Project name", text: $draft.name, prompt: Text("Required"))
                        .focused(focus, equals: .name)
                        .autocorrectionDisabled()
                }
                TextField("Display name", text: $draft.options.displayName,
                          prompt: Text(draft.target.isEmpty ? "Same as project name" : draft.target))
                    .focused(focus, equals: .displayName)
                    .disabled(!draft.supportsOptions)
            } footer: {
                if draft.isNew {
                    Text("Apps can use the project name in the X-Mailcatcher-Project header. You can’t change it later, but you can change the display name.")
                } else {
                    Text("The display name changes the label in Mailcatcher. Apps still use \(draft.project) in their mail headers.")
                }
            }
            Section {
                // LabeledContent aligns its label to a text baseline, which these controls lack.
                HStack {
                    Text("Icon")
                    Spacer()
                    symbols
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Icon")
                HStack {
                    Text("Colour")
                    Spacer()
                    colors
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Colour")
            } footer: {
                if let imageError {
                    Text(imageError).foregroundStyle(.red)
                } else {
                    Text("Choose a symbol, or use a PNG or JPEG. Mailcatcher shrinks images to 64 KB or less.")
                }
            }
            .disabled(!draft.supportsOptions)
            Section("On this Mac") {
                Picker("Sidebar count", selection: $draft.preferences.badge) {
                    Text("Unread").tag("unread")
                    Text("All messages").tag("all")
                    Text("None").tag("none")
                }
                Picker("Default view", selection: $draft.preferences.view) {
                    Text("All mail").tag("all")
                    Text("Unread").tag("unread")
                    Text("Issues only").tag("issues")
                    Text("Latest test run").tag("latest")
                }
                Toggle("Pin to top of sidebar", isOn: $draft.preferences.pinned)
                Toggle("Show issue warnings in sidebar", isOn: $draft.preferences.showHealth)
            }
        }
        .fileImporter(isPresented: $choosingImage, allowedContentTypes: [.png, .jpeg]) { result in
            switch result {
            case .success(let url): load(url)
            case .failure(let error): imageError = error.localizedDescription
            }
        }
        .onDisappear { importing?.cancel() }
    }

    private var identity: some View {
        HStack(spacing: 14) {
            artwork
                .frame(width: 60, height: 60)
                .background(tint.opacity(0.13), in: .rect(cornerRadius: 14))
                .overlay {
                    RoundedRectangle(cornerRadius: 14).strokeBorder(Color.accentColor, lineWidth: dropping ? 2 : 0)
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(draft.title).font(.title3.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                if draft.supportsOptions {
                    Text(draft.options.logo == nil ? "Drop an image here" : "Custom image").foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if importing != nil { ProgressView().controlSize(.small).accessibilityLabel("Preparing image") }
            if draft.options.logo != nil {
                Button("Remove") {
                    importing?.cancel()
                    draft.options.logo = nil
                }
                .accessibilityLabel("Remove project image")
            }
            Button("Choose Image…") { choosingImage = true }
        }
        .disabled(!draft.supportsOptions)
        .contentShape(.rect)
        .dropDestination(for: URL.self) { urls, _ in
            guard draft.supportsOptions, let url = urls.first else { return false }
            load(url)
            return true
        } isTargeted: { dropping = $0 && draft.supportsOptions }
    }

    // ProjectIcon keeps logos at sidebar size, so draw the large one here.
    @ViewBuilder private var artwork: some View {
        if let data = draft.options.logo, let image = NSImage(data: data) {
            Image(nsImage: image).resizable().scaledToFit()
                .frame(width: 44, height: 44)
                .clipShape(.rect(cornerRadius: 9))
                .accessibilityHidden(true)
        } else {
            ProjectIcon(name: draft.target, options: draft.options).font(.system(size: 28))
        }
    }

    private var symbols: some View {
        HStack(spacing: 4) {
            ForEach(ProjectSymbol.common) { symbol in
                ProjectSymbolButton(symbol: symbol, selected: draft.options.logo == nil && draft.options.icon == symbol.name) {
                    choose(symbol.name)
                }
            }
            Button("More…") { choosingSymbol = true }
                .padding(.leading, 4)
                .popover(isPresented: $choosingSymbol, arrowEdge: .bottom) {
                    ProjectSymbolPicker(selection: draft.options.logo == nil ? draft.options.icon : nil) { name in
                        choose(name)
                        choosingSymbol = false
                    }
                }
        }
    }

    private var colors: some View {
        HStack(spacing: 7) {
            ForEach(Self.palette, id: \.1) { name, hex in
                let selected = draft.options.color.lowercased() == hex
                Button { draft.options.color = hex } label: {
                    Circle().fill(Color(projectHex: hex) ?? .gray).frame(width: 20, height: 20)
                        .overlay {
                            if selected { Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.white) }
                        }
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .help(name)
                .accessibilityLabel(name)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            ColorPicker("Custom colour", selection: customColor, supportsOpacity: false)
                .labelsHidden()
                .help("Choose a custom colour")
            Button("Reset") { draft.options.color = "" }
                .disabled(draft.options.color.isEmpty)
                .accessibilityLabel("Reset project colour")
        }
    }

    private var tint: Color { draft.options.tint ?? .secondary }

    private var customColor: Binding<Color> {
        Binding {
            draft.options.tint ?? Color(projectHex: "#777b84") ?? .gray
        } set: { color in
            guard let hex = color.projectHex, hex != draft.options.color.lowercased() else { return }
            draft.options.color = hex
        }
    }

    private func choose(_ symbol: String) {
        importing?.cancel()
        draft.options.logo = nil
        draft.options.icon = symbol
    }

    private func load(_ url: URL) {
        importing?.cancel()
        imageError = nil
        importing = Task {
            do {
                let data = try await MacProjectImage.load(url)
                guard !Task.isCancelled else { return }
                draft.options.logo = data
            } catch {
                guard !Task.isCancelled else { return }
                imageError = error.localizedDescription
            }
            importing = nil
        }
    }
}

struct ProjectSymbol: Identifiable {
    let name: String
    let label: String
    var id: String { name }

    init(_ name: String, _ label: String) {
        self.name = name
        self.label = label
    }

    static let common = [
        ProjectSymbol("cloud.fill", "Cloud"), ProjectSymbol("square.3.layers.3d", "Layers"),
        ProjectSymbol("bolt.fill", "Bolt"), ProjectSymbol("shippingbox.fill", "Box"),
        ProjectSymbol("paperplane.fill", "Paper plane"), ProjectSymbol("folder.fill", "Folder"),
        ProjectSymbol("star.fill", "Star"), ProjectSymbol("envelope.fill", "Envelope")
    ]

    static let all = common + [
        ProjectSymbol("cart.fill", "Shopping cart"), ProjectSymbol("bag.fill", "Shopping bag"),
        ProjectSymbol("creditcard.fill", "Payment card"), ProjectSymbol("banknote.fill", "Money"),
        ProjectSymbol("doc.text.fill", "Document"), ProjectSymbol("newspaper.fill", "News"),
        ProjectSymbol("book.fill", "Book"), ProjectSymbol("graduationcap.fill", "Education"),
        ProjectSymbol("calendar", "Calendar"), ProjectSymbol("clock.fill", "Clock"),
        ProjectSymbol("bell.fill", "Bell"), ProjectSymbol("megaphone.fill", "Marketing"),
        ProjectSymbol("bubble.left.fill", "Chat"), ProjectSymbol("phone.fill", "Phone"),
        ProjectSymbol("person.2.fill", "People"), ProjectSymbol("building.2.fill", "Buildings"),
        ProjectSymbol("house.fill", "Home"), ProjectSymbol("globe.americas.fill", "Globe"),
        ProjectSymbol("map.fill", "Map"), ProjectSymbol("airplane", "Travel"),
        ProjectSymbol("car.fill", "Car"), ProjectSymbol("sailboat.fill", "Sailboat"),
        ProjectSymbol("mountain.2.fill", "Mountains"), ProjectSymbol("leaf.fill", "Leaf"),
        ProjectSymbol("sun.max.fill", "Sun"), ProjectSymbol("moon.fill", "Moon"),
        ProjectSymbol("flame.fill", "Flame"), ProjectSymbol("drop.fill", "Water"),
        ProjectSymbol("heart.fill", "Health"), ProjectSymbol("pawprint.fill", "Animals"),
        ProjectSymbol("fork.knife", "Food"), ProjectSymbol("cup.and.saucer.fill", "Coffee"),
        ProjectSymbol("music.note", "Music"), ProjectSymbol("camera.fill", "Camera"),
        ProjectSymbol("film.fill", "Film"), ProjectSymbol("gamecontroller.fill", "Games"),
        ProjectSymbol("paintbrush.fill", "Design"), ProjectSymbol("hammer.fill", "Build"),
        ProjectSymbol("wrench.and.screwdriver.fill", "Tools"), ProjectSymbol("gearshape.fill", "Settings"),
        ProjectSymbol("terminal.fill", "Terminal"), ProjectSymbol("cpu.fill", "Processor"),
        ProjectSymbol("server.rack", "Server"), ProjectSymbol("externaldrive.fill", "Storage"),
        ProjectSymbol("lock.fill", "Security"), ProjectSymbol("key.fill", "Sign in"),
        ProjectSymbol("chart.bar.fill", "Chart"), ProjectSymbol("hexagon.fill", "Hexagon")
    ]
}

private struct ProjectSymbolButton: View {
    let symbol: ProjectSymbol
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol.name).font(.body)
                .frame(width: 28, height: 28)
                .foregroundStyle(selected ? Color.accentColor : .secondary)
                .background(Color.primary.opacity(selected ? 0.1 : hovering ? 0.06 : 0), in: .rect(cornerRadius: 7))
                .overlay {
                    RoundedRectangle(cornerRadius: 7).strokeBorder(Color.accentColor, lineWidth: selected ? 1 : 0)
                }
                .contentShape(.rect(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(symbol.label)
        .accessibilityLabel(symbol.label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct ProjectSymbolPicker: View {
    let selection: String?
    let choose: (String) -> Void
    @State private var search = ""

    private var matches: [ProjectSymbol] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return ProjectSymbol.all }
        let found = ProjectSymbol.all.filter {
            $0.label.localizedStandardContains(query) || $0.name.localizedStandardContains(query)
        }
        let exact = query.lowercased()
        guard !found.contains(where: { $0.name == exact }),
              NSImage(systemSymbolName: exact, accessibilityDescription: nil) != nil else { return found }
        return [ProjectSymbol(exact, exact)] + found
    }

    var body: some View {
        let matches = matches
        VStack(spacing: 10) {
            TextField("Search or enter an SF Symbol name", text: $search)
                .textFieldStyle(.roundedBorder)
                .onSubmit { if let first = matches.first, !search.isEmpty { choose(first.name) } }
            ScrollView {
                if matches.isEmpty {
                    Text("No matching symbol").foregroundStyle(.secondary).padding(.top, 40)
                } else {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(30), spacing: 6), count: 8), spacing: 6) {
                        ForEach(matches) { symbol in
                            ProjectSymbolButton(symbol: symbol, selected: selection == symbol.name) { choose(symbol.name) }
                        }
                    }
                }
            }
            .frame(height: 216)
            HStack {
                Button("Use Default Icon") { choose("") }.disabled(selection == "")
                Spacer()
            }
        }
        .padding(14)
        .frame(width: 314)
    }
}

// MARK: Rules

struct ProjectRulesPage: View {
    let draft: ProjectDraft
    let focus: FocusState<ProjectField?>.Binding

    var body: some View {
        Form {
            ProjectSupportNotice(draft: draft)
            Section {
                ProjectMatchPreview(count: draft.changedMessages)
            } footer: {
                Text("Mailcatcher checks senders first, then domains, recipients and subjects. Test runs and project headers take priority over these rules.")
            }
            let suggestions = draft.suggestions
            ForEach(ProjectRule.allCases, id: \.self) { rule in
                if rule == .sender || draft.supportsOptions {
                    ProjectRuleSection(draft: draft, rule: rule, focus: focus)
                }
                if rule == .domain || (rule == .sender && !draft.supportsOptions), !suggestions.isEmpty {
                    ProjectSuggestions(draft: draft, suggestions: suggestions)
                }
            }
        }
    }
}

private struct ProjectMatchPreview: View {
    let count: Int

    var body: some View {
        Label {
            Text(count == 0 ? "No loaded messages will change projects" :
                 count == 1 ? "1 loaded message will change projects when you save" :
                 "\(count) loaded messages will change projects when you save")
                .contentTransition(.numericText())
        } icon: {
            Image(systemName: count == 0 ? "tray" : "tray.and.arrow.down.fill")
                .foregroundStyle(count == 0 ? Color.secondary : .accentColor)
        }
    }
}

private struct ProjectRuleSection: View {
    let draft: ProjectDraft
    let rule: ProjectRule
    let focus: FocusState<ProjectField?>.Binding

    var body: some View {
        let entry = Binding(get: { draft.entries[rule] ?? "" }, set: {
            draft.entries[rule] = $0
            draft.entryErrors[rule] = nil
        })
        Section {
            HStack {
                TextField(rule.title, text: entry, prompt: Text(rule.prompt))
                    .labelsHidden()
                    .multilineTextAlignment(.leading)
                    .autocorrectionDisabled()
                    .focused(focus, equals: .rule(rule))
                    .onSubmit(add)
                Button("Add", action: add)
                    .disabled(entry.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityLabel("Add to \(rule.title.lowercased())")
            }
            ForEach(draft.values(rule), id: \.self) { value in
                HStack {
                    Text(value).textSelection(.enabled).lineLimit(1).truncationMode(.middle).help(value)
                    Spacer()
                    Button("Remove \(value)", systemImage: "minus.circle") { draft.remove(value, from: rule) }
                        .buttonStyle(.borderless)
                        .labelStyle(.iconOnly)
                        .help("Remove")
                }
                .contextMenu { Button("Remove", role: .destructive) { draft.remove(value, from: rule) } }
            }
        } header: {
            Text(rule.title)
        } footer: {
            if let error = draft.entryErrors[rule] {
                Text(error).foregroundStyle(.red)
            } else if let note {
                Text(note)
            }
        }
    }

    private var note: String? {
        switch rule {
        case .sender: nil
        case .domain: "A domain matches exactly. Provider rules start with *. and include the domain and its subdomains."
        case .recipient: "Matches the SMTP recipient, including Bcc."
        case .keyword: "Matches any part of the subject. Capitalisation doesn’t matter."
        case .tag: "Mailcatcher adds these tags to the project’s mail."
        }
    }

    private func add() {
        draft.add(rule)
        focus.wrappedValue = .rule(rule)
    }
}

private struct ProjectSuggestions: View {
    let draft: ProjectDraft
    let suggestions: [ProjectDraft.Suggestion]

    var body: some View {
        Section("Recent unsorted senders") {
            ForEach(suggestions) { item in
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.address).lineLimit(1).truncationMode(.middle).help(item.address)
                        Text(item.count == 1 ? "1 message" : "\(item.count) messages")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Add Sender") { draft.add(item.address, to: .sender) }
                        .accessibilityLabel("Add sender \(item.address)")
                    if draft.supportsOptions {
                        Button("Add Domain") { draft.add(item.domain, to: .domain) }
                            .help("Match every sender at \(item.domain)")
                            .accessibilityLabel("Add domain \(item.domain)")
                    }
                }
            }
        }
    }
}

// MARK: Notifications

struct ProjectNotificationsPage: View {
    @Bindable var draft: ProjectDraft

    private static let sounds: [String] = {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: "/System/Library/Sounds")) ?? []
        return files.map { ($0 as NSString).deletingPathExtension }.sorted()
    }()

    var body: some View {
        let alerts = draft.mailbox.alerts
        let muted = draft.preferences.notifications == "off"
        Form {
            if !alerts.enabled {
                Section {
                    HStack {
                        Label("Mailcatcher notifications are off on this Mac.", systemImage: "bell.slash")
                        Spacer()
                        Button("Turn On") { Task { await alerts.setEnabled(true) } }.disabled(alerts.changing)
                    }
                    if let notice = alerts.notice { Text(notice).foregroundStyle(.secondary) }
                } footer: {
                    Text("Turning them on applies to every project straight away.")
                }
            }
            Section {
                Picker("Notify me about", selection: $draft.preferences.notifications) {
                    Text("All mail").tag("all")
                    Text("Issues only").tag("issues")
                    Text("Errors only").tag("errors")
                    Text("Off").tag("off")
                }
                sound.disabled(muted)
                Toggle("One notification per test run", isOn: $draft.preferences.groupByRun).disabled(muted)
            } footer: {
                Text("Issues include warnings and errors.")
            }
            Section {
                Toggle("Mute until tomorrow", isOn: Binding(
                    get: { draft.preferences.temporarilyMuted },
                    set: { enabled in
                        draft.preferences.mutedUntil = enabled ? Calendar.current.dateInterval(of: .day, for: .now)?.end : nil
                    }))
                Toggle("Quiet hours", isOn: $draft.preferences.quiet)
                if draft.preferences.quiet {
                    hour("From", $draft.preferences.quietStart)
                    hour("To", $draft.preferences.quietEnd)
                }
            } footer: {
                if draft.preferences.quiet { Text(quietNote) }
            }
            .disabled(muted)
        }
    }

    private var sound: some View {
        LabeledContent("Sound") {
            let choice = draft.preferences.sound
            HStack {
                if !["default", "none"].contains(choice) {
                    Button("Play \(choice)", systemImage: "play.circle") { NSSound(named: choice)?.play() }
                        .buttonStyle(.borderless)
                        .labelStyle(.iconOnly)
                        .help("Play sound")
                }
                Picker("Sound", selection: $draft.preferences.sound) {
                    Text("Default").tag("default")
                    Text("None").tag("none")
                    Divider()
                    ForEach(Self.sounds, id: \.self) { Text($0).tag($0) }
                    if !["default", "none"].contains(choice) && !Self.sounds.contains(choice) {
                        Text("\(choice) (not on this Mac)").tag(choice)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
    }

    private func hour(_ title: String, _ selection: Binding<Int>) -> some View {
        Picker(title, selection: selection) {
            ForEach(0..<24, id: \.self) { Text(Self.label($0)).tag($0) }
        }
    }

    private static func label(_ hour: Int) -> String {
        let date = Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: .now) ?? .now
        return date.formatted(date: .omitted, time: .shortened)
    }

    private var quietNote: String {
        let start = draft.preferences.quietStart
        let end = draft.preferences.quietEnd
        if start == end { return "The start and end match, so this project stays quiet all day." }
        return "This project won’t notify you from \(Self.label(start)) until \(Self.label(end))\(end < start ? " the next day" : "")."
    }
}

// MARK: Testing

struct ProjectTestingPage: View {
    @Bindable var draft: ProjectDraft

    var body: some View {
        Form {
            ProjectSupportNotice(draft: draft)
            Section {
                let choice = draft.mailbox.stationTitle(draft.preferences.workstation)
                Picker("Default workstation", selection: Binding(
                    get: { choice }, set: { draft.preferences.workstation = $0 }
                )) {
                    Text("Any workstation").tag("")
                    let stations = draft.mailbox.stations
                    ForEach(stations, id: \.self) { Text($0).tag($0) }
                    if !choice.isEmpty && !stations.contains(choice) { Text("\(choice) (not found)").tag(choice) }
                }
            } footer: {
                Text("Filters the inbox when you open this project on this Mac.")
            }
            Section {
                Picker("Environment", selection: environment) {
                    Text("Detect automatically").tag("")
                    Divider()
                    ForEach(environments, id: \.self) { Text($0.capitalized).tag($0) }
                }
                TextField("Expected sender", text: $draft.options.expectedSender, prompt: Text("Any sender"))
                    .autocorrectionDisabled()
                TextField("Expected link host", text: $draft.options.expectedLinkHost, prompt: Text("Any host"))
                    .autocorrectionDisabled()
            } header: {
                Text("Checks")
            } footer: {
                Text("Mailcatcher adds a warning when the sender differs or a web link goes outside this host. It allows subdomains. Automatic detection uses workstation names, tags and links.")
            }
            .disabled(!draft.supportsOptions)
            smtp
        }
    }

    private var smtp: some View {
        Section {
            Toggle("Separate SMTP port", isOn: $draft.usesPort)
                // Let people turn off a saved port even when they can't add one.
                .disabled(!draft.canAddPort && !(draft.supportsOptions && draft.usesPort))
            if draft.usesPort {
                TextField("Port", text: $draft.port, prompt: Text("1024 to 65535"))
                    .monospacedDigit()
                    .disabled(!draft.supportsOptions)
                if draft.savedPort != 0 && draft.result.smtpPort == draft.savedPort {
                    if let address = draft.mailbox.nearby.status?.projectSMTP?[draft.target],
                       address == "127.0.0.1:\(draft.savedPort)", draft.mailbox.listening {
                        LabeledContent("SMTP address") {
                            Text(verbatim: address).textSelection(.enabled)
                            CopyButton(title: "Copy", value: address)
                        }
                    } else {
                        Label("This port isn’t listening. Check the listener or choose another port.",
                              systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                }
            }
        } header: {
            Text("SMTP on this Mac")
        } footer: {
            if draft.mailbox.listening && !draft.canAddPort {
                Text("Update the local listener to add a port.")
            } else if draft.mailbox.listening {
                Text("The local listener sorts mail sent to this port into the project. Other devices can’t send to it.")
            } else {
                Text("Start the listener on this Mac to add a port.")
            }
        }
    }

    private var environment: Binding<String> {
        Binding {
            draft.options.environment.lowercased() == "auto" ? "" : draft.options.environment
        } set: { draft.options.environment = $0 }
    }

    private var environments: [String] {
        let known = ["development", "staging", "production"]
        let choice = environment.wrappedValue
        return choice.isEmpty || known.contains(choice) ? known : known + [choice]
    }
}

// MARK: Storage

struct ProjectStoragePage: View {
    @Bindable var draft: ProjectDraft
    let delete: () -> Void
    @State private var commands = ProjectCommands()

    private static let choices = [1, 2, 4, 6, 12, 24, 48, 72, 168, 336, 720]

    var body: some View {
        Form {
            ProjectSupportNotice(draft: draft)
            Section {
                Picker("Keep mail for", selection: $draft.options.retentionHours) {
                    Text(draft.hostRetention.map { "Same as host (\(Self.label($0)))" } ?? "Same as host").tag(0)
                    ForEach(retention, id: \.self) { Text(Self.label(Double($0) * 3600)).tag($0) }
                }
                .disabled(!draft.supportsOptions || draft.hostRetention == nil)
            } footer: {
                if draft.hostRetention == nil {
                    Text("Reconnect to see the host’s limit.")
                } else {
                    Text("Older mail moves to Trash. Saved examples skip this step. All mail expires at the host’s limit.")
                }
            }
            if !draft.isNew {
                mail
                Section {
                    Toggle("Archive project", isOn: $draft.options.archived).disabled(!draft.supportsOptions)
                } footer: {
                    Text("Archiving hides the project from the sidebar and keeps its mail and rules. Turn this off to bring it back.")
                }
            }
            if draft.canDelete {
                Section {
                    Button("Delete Project…", role: .destructive, action: delete)
                        .foregroundStyle(.red)
                        .disabled(draft.conflict != nil)
                } footer: {
                    Text("Deletes the project’s settings and rules. Its mail stays in Mailcatcher.")
                }
            }
        }
    }

    private var mail: some View {
        let messages = draft.mailbox.messages.filter { $0.project == draft.project }
        let saved = draft.mailbox.savedIDs
        let examples = messages.filter { saved.contains($0.id) }.count
        return Section {
            LabeledContent("Loaded messages", value: messages.count.formatted())
            LabeledContent("Saved examples", value: examples.formatted())
            if draft.supportsOptions {
                HStack {
                    Button("Clear Messages…", role: .destructive) {
                        commands.prepareClear(draft.project, mailbox: draft.mailbox)
                    }
                    .foregroundStyle(.red)
                    .disabled(commands.busy || draft.conflict != nil || draft.edited)
                    Spacer()
                    ProjectActivity(commands: commands).environment(draft.mailbox)
                }
                if draft.edited { Text("Save or discard your changes before clearing mail.").foregroundStyle(.secondary) }
            }
        } header: {
            Text("Mail")
        } footer: {
            Text("Clear Messages keeps saved examples. To bring mail back before it expires, use Undo or open Settings → Projects → Trash.")
        }
    }

    private var retention: [Int] {
        guard let host = draft.hostRetention else { return selected }
        return Array(Set(Self.choices.filter { Double($0) * 3600 < host } + selected)).sorted()
    }

    private var selected: [Int] { draft.options.retentionHours > 0 ? [draft.options.retentionHours] : [] }

    private static func label(_ seconds: TimeInterval) -> String {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .full
        formatter.allowedUnits = seconds >= 172_800 ? [.day, .hour] : [.hour, .minute]
        formatter.zeroFormattingBehavior = .dropAll
        return formatter.string(from: seconds) ?? ""
    }
}

// MARK: Shared

private struct ProjectSupportNotice: View {
    let draft: ProjectDraft

    var body: some View {
        if draft.supportsRules && !draft.supportsOptions {
            Section {
                Label("Update your \(draft.mailbox.relay == nil ? "listener" : "relay") to use every project setting. For now, you can change senders and settings for this Mac.",
                      systemImage: "arrow.up.circle")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

extension Color {
    fileprivate init?(projectHex value: String) {
        let digits = value.hasPrefix("#") ? value.dropFirst() : value[...]
        guard digits.count == 6, digits.allSatisfy(\.isHexDigit), let number = Int(digits, radix: 16) else { return nil }
        self.init(.sRGB, red: Double(number >> 16) / 255, green: Double(number >> 8 & 0xff) / 255, blue: Double(number & 0xff) / 255)
    }

    fileprivate var projectHex: String? {
        guard let color = NSColor(self).usingColorSpace(.sRGB) else { return nil }
        let parts = [color.redComponent, color.greenComponent, color.blueComponent].map { Int((min(1, max(0, $0)) * 255).rounded()) }
        return String(format: "#%02x%02x%02x", parts[0], parts[1], parts[2])
    }
}
#endif
