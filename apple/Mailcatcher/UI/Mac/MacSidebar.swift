#if os(macOS)
import SwiftUI

struct MacSidebar: View {
    @Inbox private var inbox
    @AppStorage("sidebar.projectsExpanded") private var projectsOpen = true
    @AppStorage("sidebar.workstationsExpanded") private var stationsOpen = true
    let showSettings: (SettingsPage) -> Void

    var body: some View {
        let state = inbox.state, mailbox = inbox.mailbox, context = inbox.context, all = inbox.all, folders = inbox.personal.folders
        VStack(spacing: 0) {
            WindowControlsRow()
            HStack(spacing: 9) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 42, height: 42).padding(-4).accessibilityHidden(true)
                Text("Mailcatcher").type(16, .bold, tracking: -0.3)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 13).padding(.bottom, 9).background(WindowDrag())
            ScrollView {
                VStack(spacing: 0) {
                    SidebarRow(scope: .inbox, title: "Inbox", symbol: "tray", count: all.count)
                    SidebarRow(scope: .starred, title: "Starred", symbol: "star", count: all.count { context.starred.contains($0.id) })
                    if inbox.offers(.journeys) { SidebarRow(place: .journeys, title: "Journeys", symbol: "point.bottomleft.forward.to.point.topright.scurvepath") }
                    if inbox.offers(.templates) { SidebarRow(place: .templates, title: "Templates", symbol: "square.3.layers.3d") }
                    SidebarRow(place: .fleet, title: "Fleet", symbol: "point.3.connected.trianglepath.dotted")

                    SidebarHeading("Smart folders", add: "New Smart Folder") { state.pop == .folder ? state.pop = nil : inbox.newFolder() }
                    ForEach(folders) { folder in
                        SidebarRow(scope: .folder(folder.id), title: folder.name, symbol: SidebarRow.folder, count: all.count { InboxRules.matches($0, folder, context) }, hidden: folder.search != nil)
                            .contextMenu { FolderMenu(folder: folder) }
                    }

                    SidebarHeading("Projects", open: $projectsOpen, add: "New Project") { state.inbox.project = ProjectEdit() }
                    if projectsOpen { ForEach(inbox.projects, id: \.self) { ProjectRow(name: $0) } }

                    if !mailbox.stations.isEmpty {
                        SidebarHeading("Workstations", open: $stationsOpen)
                        if stationsOpen { ForEach(mailbox.stations, id: \.self) { StationRow(name: $0) } }
                    }
                }
                .padding(.horizontal, 8).padding(.bottom, 8)
            }
            .scrollIndicators(.never)
            InboxNotices(showSettings: showSettings).padding(.horizontal, 8)
            footer
        }
        .accessibilityElement(children: .contain).accessibilityLabel("Sidebar")
    }

    private var footer: some View {
        HStack(spacing: 9) {
            Button { showSettings(inbox.mailbox.pending.isEmpty ? .general : .devices) } label: {
                Image(systemName: "gearshape").font(.system(size: 14)).frame(width: 17, height: 17).padding(.horizontal, 5).padding(.vertical, 4).contentShape(.rect)
            }
            .buttonStyle(.plain).hoverWash(6).accessibilityLabel("Settings").help("Settings")
            Look.edge.frame(width: 1, height: 17)
            Button { inbox.state.pop = inbox.state.pop == .listener ? nil : .listener } label: {
                HStack(spacing: 7) { ListenerDot(); ListenerText().lineLimit(1).minimumScaleFactor(0.85) }.padding(.horizontal, 5).padding(.vertical, 4).contentShape(.rect)
            }
            .buttonStyle(.plain).hoverWash(6).popAnchor(.listener).help("Simulate delivery problems")
            Spacer(minLength: 0)
        }
        .type(12).foregroundStyle(Look.muted).padding(.horizontal, 12).frame(height: 38).topEdge()
    }
}

struct ListenerDot: View {
    @Environment(Mailbox.self) private var mailbox
    var body: some View { StatusDot(state: MacFleetWork.shared.simulator.activePort != nil ? .waiting : mailbox.listening ? .on : mailbox.starting ? .waiting : .off) }
}

struct ListenerText: View {
    @Environment(Mailbox.self) private var mailbox
    var body: some View {
        // The port someone's app has to use, so never a guess.
        let port = mailbox.nearby.status?.smtp?.split(separator: ":").last.map(String.init) ?? "1025"
        Text(MacFleetWork.shared.simulator.activePort.map { "Simulating on \(String($0))" } ?? (mailbox.listening ? "Listening on \(port)" : mailbox.starting ? "Starting…" : "Listener offline"))
    }
}

/// `.sec`: a heading that can fold its section away.
private struct SidebarHeading: View {
    let title: String
    var open: Binding<Bool>?
    var add: String?
    var action: () -> Void = {}
    @State private var hovered = false

    init(_ title: String, open: Binding<Bool>? = nil, add: String? = nil, action: @escaping () -> Void = {}) {
        self.title = title; self.open = open; self.add = add; self.action = action
    }

    var body: some View {
        HStack(spacing: 4) {
            if let open {
                Button { open.wrappedValue.toggle() } label: {
                    HStack(spacing: 4) {
                        Text(title)
                        Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).rotationEffect(.degrees(open.wrappedValue ? 90 : 0))
                            .opacity(hovered || !open.wrappedValue ? 1 : 0)
                        Spacer(minLength: 0)
                    }
                    .frame(maxHeight: .infinity).contentShape(.rect)
                }
                .buttonStyle(.plain).accessibilityLabel(title).accessibilityValue(open.wrappedValue ? "Expanded" : "Collapsed").accessibilityAddTraits(.isHeader)
            } else { Text(title).accessibilityAddTraits(.isHeader); Spacer(minLength: 0) }
            if let add {
                Button(action: action) { Image(systemName: "plus").font(.system(size: 11.5)).frame(width: 14, height: 14).padding(2).contentShape(.rect) }
                    .buttonStyle(.plain).hoverWash(5).accessibilityLabel(add).help(add)
                    .modifier(FolderAnchor(on: add == "New Smart Folder"))
            }
        }
        .type(11.5, .semibold).foregroundStyle(Look.muted).padding(.horizontal, 6).frame(height: 25).padding(.top, 9)
        .onHover { hovered = $0 }
    }

    private struct FolderAnchor: ViewModifier {
        let on: Bool
        func body(content: Content) -> some View { if on { content.popAnchor(.folder) } else { content } }
    }
}

/// `.n`: one place to go.
private struct SidebarRow: View {
    @Environment(MacState.self) private var state
    var scope: MacScope?
    var place: MacPlace = .mail
    let title: String
    let symbol: String
    var count = 0
    /// Named after a search, which can hold an address.
    var hidden = false
    static let folder = "smart folder"

    var body: some View {
        Button { if let scope { state.show(scope) } else { state.go(place) } } label: {
            RowFace(selected: selected, count: count > 0 ? "\(count)" : "") {
                Group { if symbol == Self.folder { SmartFolderIcon() } else { Image(systemName: symbol).font(.system(size: 13)) } }.foregroundStyle(selected ? Look.blue : Look.muted)
            } title: { if hidden { Masked(title, holds: false) } else { Text(title) } }
        }
        .buttonStyle(.plain).modifier(Glow(scope: scope)).accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(count > 0 ? "\(count) emails" : "")
    }

    private var selected: Bool { scope.map { state.place == .mail && state.scope == $0 } ?? (state.place == place) }
}

/// A folder with a filter in it. The system's own symbol is too wide here.
private struct SmartFolderIcon: View {
    var body: some View {
        Image(systemName: "folder").resizable().scaledToFit().frame(width: 15, height: 14)
            .overlay { Image(systemName: "line.3.horizontal.decrease").font(.system(size: 5.5, weight: .semibold)).offset(y: 1.5) }
    }
}

private struct RowFace<Icon: View, Title: View, Trailing: View>: View {
    let selected: Bool
    var drop = false
    var count = ""
    @ViewBuilder var icon: Icon
    @ViewBuilder var title: Title
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 8) {
            icon.frame(width: 16, height: 16).accessibilityHidden(true)
            title.type(13, selected ? .medium : .regular).lineLimit(1).truncationMode(.tail).padding(.bottom, 1)
            Spacer(minLength: 0)
            if !count.isEmpty { Text(count).font(.system(size: 11)).monospacedDigit().foregroundStyle(Look.hint).fixedSize() }
            trailing
        }
        .padding(.horizontal, 8).frame(height: 27).contentShape(.rect)
        .hoverWash(7, on: selected || drop, selected: drop ? Look.selection : Look.wash2)
        .overlay { if drop { RoundedRectangle(cornerRadius: 7).strokeBorder(Look.accent, lineWidth: 1.5) } }
    }
}

extension RowFace where Trailing == EmptyView {
    init(selected: Bool, count: String = "", @ViewBuilder icon: () -> Icon, @ViewBuilder title: () -> Title) {
        self.init(selected: selected, count: count, icon: icon, title: title) { EmptyView() }
    }
}

/// `.gain`: a row lights up once when something lands in it.
private struct Glow: ViewModifier {
    @Environment(MacState.self) private var state
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var lit = false
    let scope: MacScope?
    func body(content: Content) -> some View {
        content
            .background { RoundedRectangle(cornerRadius: 7).fill(Look.selection).strokeBorder(Look.accent, lineWidth: 1.5).opacity(lit ? 1 : 0) }
            .task(id: state.inbox.gained) {
                guard let scope, state.inbox.gained == scope else { return }
                withAnimation(reduce ? nil : .easeOut(duration: 0.3)) { lit = true }
                try? await Task.sleep(for: .milliseconds(300))
                withAnimation(reduce ? nil : .easeIn(duration: 0.7)) { lit = false }
                if state.inbox.gained == scope { state.inbox.gained = nil }
            }
    }
}

private struct FolderMenu: View {
    @Inbox private var inbox
    let folder: SmartFolder
    var body: some View {
        Button("Edit Smart Folder…", systemImage: "slider.horizontal.3") { inbox.newFolder(folder) }
        Divider()
        Button("Delete Smart Folder", systemImage: "trash", role: .destructive) {
            let old = inbox.personal.folders, state = inbox.state, personal = inbox.personal
            personal.folders.removeAll { $0.id == folder.id }
            if state.scope == .folder(folder.id) { state.show(.inbox) }
            state.say("Smart folder deleted") { personal.folders = old }
        }
    }
}

private struct ProjectRow: View {
    @Inbox private var inbox
    @State private var hovered = false
    @State private var targeted = false
    let name: String

    var body: some View {
        let mailbox = inbox.mailbox, commands = inbox.commands, state = inbox.state
        let prefs = mailbox.preferences(for: name), items = inbox.all.filter { $0.project == name }
        let count = prefs.badge == "none" ? 0 : prefs.badge == "unread" ? items.count { !mailbox.projectLibrary.readIDs.contains($0.id) } : items.count
        let selected = state.place == .mail && state.scope == .project(name)
        let accepts = name != "Unsorted" && !commands.busy, drop = targeted || commands.assignment?.request.name == name
        Button { state.show(.project(name)) } label: {
            RowFace(selected: selected, drop: drop, count: hovered && !drop || count == 0 ? "" : "\(count)") {
                InboxProjectIcon(project: name)
            } title: {
                HStack(spacing: 5) {
                    Text(mailbox.projectTitle(name)).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if prefs.pinned { mark("pin.fill", "Pinned") }
                    if prefs.notifications == "off" || prefs.temporarilyMuted { mark("bell.slash", "Muted") }
                    if prefs.showHealth, items.contains(where: \.hasErrors) { mark("exclamationmark.octagon", "Emails with errors", Look.red) }
                    else if prefs.showHealth, items.contains(where: Self.delivery) { mark("exclamationmark.triangle", "Emails with delivery issues", Look.warn) }
                }
            } trailing: { if hovered && !drop { Color.clear.frame(width: 18, height: 18) } }
        }
        .buttonStyle(.plain).modifier(Glow(scope: .project(name)))
        .overlay(alignment: .trailing) {
            // Beside the button, so opening the menu doesn't open the project.
            Menu { ProjectMenu(name: name) } label: {
                Image(systemName: "ellipsis").font(.system(size: 11, weight: .semibold)).foregroundStyle(Look.muted).frame(width: 20, height: 18).contentShape(.rect)
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().hoverWash(5).padding(.trailing, 6)
            .opacity(hovered && !drop ? 1 : 0).accessibilityLabel("Actions for \(mailbox.projectTitle(name))").help("Project actions")
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(count == 0 ? "" : prefs.badge == "unread" ? "\(count) unread" : "\(count) emails")
        .onHover { hovered = $0 }
        .contextMenu { ProjectMenu(name: name) }
        .dropDestination(for: MailDrag.self) { drags, _ in
            guard accepts, !drags.isEmpty, drags.allSatisfy({ $0.source == commands.dragSource }) else { return false }
            commands.prepareAssignment(name, ids: Set(drags.flatMap(\.ids)), quick: NSEvent.modifierFlags.contains(.option), mailbox: mailbox)
            return true
        } isTargeted: { targeted = $0 && accepts }
        .popover(item: Binding(get: { commands.assignment?.request.name == name ? commands.assignment : nil },
                               set: { if commands.assignment?.request.name == name { commands.assignment = $0 } }), arrowEdge: .trailing) { draft in
            AssignmentPopover(commands: commands, draft: draft).environment(mailbox)
        }
    }

    /// Design and privacy advice has its own place in Checks. Counting it or
    /// staging links here would mark nearly every project.
    private static func delivery(_ message: Message) -> Bool {
        message.issues.contains { !$0.rule.hasPrefix("a11y.") && !$0.rule.hasPrefix("privacy.") && $0.rule != "link.staging" }
    }

    private func mark(_ symbol: String, _ label: String, _ color: Color = Look.hint) -> some View {
        Image(systemName: symbol).font(.system(size: 9.5)).foregroundStyle(color).accessibilityLabel(label).help(label)
    }
}

/// Everything the project's row could do before, in the same order.
struct ProjectMenu: View {
    @Inbox private var inbox
    let name: String
    var body: some View {
        let mailbox = inbox.mailbox, commands = inbox.commands, prefs = mailbox.preferences(for: name)
        let edit = { (tab: ProjectTab) in inbox.state.inbox.project = ProjectEdit(name: name, tab: tab) }
        if name != "Unsorted" {
            Button("Project Settings…", systemImage: "gearshape") { edit(.appearance) }
            Button("Edit Senders…", systemImage: "person.2") { edit(.rules) }
            Divider()
        }
        Button("Mark All as Read", systemImage: "envelope.open") { commands.markRead(name, mailbox: mailbox) }.disabled(commands.busy)
        Button(prefs.pinned ? "Unpin Project" : "Pin Project", systemImage: prefs.pinned ? "pin.slash" : "pin") {
            var next = prefs
            next.pinned.toggle()
            mailbox.projectLibrary.set(next, for: name)
        }
        let muted = prefs.notifications == "off" || prefs.temporarilyMuted
        Button(muted ? "Unmute Notifications" : "Mute Notifications", systemImage: muted ? "bell" : "bell.slash") {
            var next = prefs
            if next.notifications == "off" { next.notifications = next.previousNotifications ?? "all" }
            else if !muted { next.previousNotifications = next.notifications; next.notifications = "off" }
            next.mutedUntil = nil
            mailbox.projectLibrary.set(next, for: name)
        }
        if mailbox.projectOptions != nil {
            Button("Export Messages…", systemImage: "square.and.arrow.up") { commands.export(name, mailbox: mailbox) }.disabled(commands.busy)
            Divider()
            if name != "Unsorted" { Button("Archive Project…", systemImage: "archivebox") { edit(.storage) } }
            Button("Clear Messages…", systemImage: "trash", role: .destructive) { commands.prepareClear(name, mailbox: mailbox) }.disabled(commands.busy)
        }
    }
}

private struct StationRow: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacState.self) private var state
    let name: String
    var body: some View {
        let selected = state.place == .mail && state.scope == .station(name), online = mailbox.online(name), waiting = waiting
        Button { state.show(.station(name)) } label: {
            RowFace(selected: selected, count: waiting > 0 ? "\(waiting)" : "") {
                Image(systemName: stationGlyph(name)).font(.system(size: 12)).foregroundStyle(selected ? Look.blue : Look.muted)
            } title: { Text(name) } trailing: { StatusDot(state: online ? .on : .off) }
        }
        .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue((online ? "Online" : "Offline") + (waiting > 0 ? ", \(waiting) waiting to upload" : ""))
        .help(online ? name : "\(name) hasn’t reported for two minutes")
    }

    private var waiting: Int {
        if mailbox.nearby.status?.name == name || mailbox.localUploader?.name == name, let pending = mailbox.nearby.status?.pending { return pending }
        return mailbox.fleet.status?.workstations?.first { $0.name == name }?.pending ?? 0
    }
}

/// Things that need someone, in the sidebar's own style. Usually empty.
struct InboxNotices: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(ProjectCommands.self) private var commands
    let showSettings: (SettingsPage) -> Void

    var body: some View {
        VStack(spacing: 1) {
            if commands.busy {
                HStack(spacing: 8) { Spinner(size: 12).frame(width: 16); Text(commands.progress).lineLimit(1); Spacer(minLength: 0) }
                    .type(12).foregroundStyle(Look.muted).padding(.horizontal, 8).frame(height: 27)
            }
            if !mailbox.pending.isEmpty {
                row(mailbox.pending.count == 1 ? "Pairing request" : "\(mailbox.pending.count) pairing requests", "person.badge.plus", Look.blue) { showSettings(.devices) }
            }
            if mailbox.connectionIssue != nil || mailbox.partial {
                row(mailbox.hasExpiredUploads ? "Mail expired" : mailbox.connectionIssue == nil ? "Mail still uploading" : "Check connection", "exclamationmark.triangle", Look.warn) { showSettings(Self.page(mailbox)) }
                    .help(mailbox.hasExpiredUploads ? "Mail expired before it could upload" : mailbox.connectionIssue ?? "Some mail may still be on a workstation")
            }
            SidebarUpdate().padding(.horizontal, -6).padding(.bottom, 4)
        }
    }

    private func row(_ title: String, _ symbol: String, _ color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol).font(.system(size: 12)).frame(width: 16)
                Text(title).type(12.5, .medium).lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(color).padding(.horizontal, 8).frame(height: 27).contentShape(.rect)
        }
        .buttonStyle(.plain).hoverWash(7)
    }

    static func page(_ mailbox: Mailbox) -> SettingsPage {
        if mailbox.credentialError != nil { return .devices }
        let local = mailbox.nearby
        if local.error != nil || (local.status?.expiredUploads ?? 0) > 0 { return .local }
        return mailbox.fleet.error == nil && (local.status?.pending ?? 0) > 0 ? .local : .devices
    }
}
#endif
