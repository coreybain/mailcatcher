#if os(macOS)
import SwiftUI

// Point at part of an email, say what's wrong, and an agent gets the rest.

/// The reader toolbar's button, between View As and the inspector.
struct MacFixButton: View {
    @Environment(MacState.self) private var state
    @Environment(MacData.self) private var data
    @Environment(Mailbox.self) private var mailbox
    private let agents = MacAgents.shared

    var body: some View {
        if agents.available(data), let message = mailbox.messages.first(where: { $0.id == state.selection }) {
            IconButton("Fix with an Agent", "hand.point.up.left", on: state.fixing) {
                if state.fixing { agents.stop(state) } else { agents.begin(message, state) }
            }
        }
    }
}

/// Both items for the Message menu.
struct MacFixCommands: View {
    let model: MacModel
    let mailbox: Mailbox
    var body: some View {
        let state = model.state, agents = MacAgents.shared, message = mailbox.messages.first { $0.id == state.selection }
        if agents.available(model.data) {
            Button("Fix with an Agent") { if let message { agents.begin(message, state) } }
                .keyboardShortcut("e", modifiers: [.command, .shift]).disabled(message == nil || state.place != .mail)
            Button("Fix Requests…") { state.pop = nil; state.panel = .fixes }
        }
    }
}

/// `.note`: under the subject while someone is choosing.
struct MacFixStrip: View {
    @Environment(MacState.self) private var state
    private let agents = MacAgents.shared
    @State private var monitor: Any?

    var body: some View {
        if state.fixing {
            HStack(spacing: 8) {
                Image(systemName: "hand.point.up.left").font(.system(size: 12)).foregroundStyle(Look.blue)
                Text("Click a part, drag around an area, or select some text.").foregroundStyle(Look.ink).lineLimit(1)
                Spacer(minLength: 0)
                if state.mainWidth >= 560 { Text("↑ larger  ↓ smaller").foregroundStyle(Look.hint) }
                Button("Cancel") { agents.stop(state) }.buttonStyle(.macLink(12))
            }
            .type(12).padding(.horizontal, 16).padding(.vertical, 6).frame(minHeight: 28).bottomEdge()
            .transition(.offset(y: -8).combined(with: .opacity))
            .onAppear(perform: listen).onDisappear(perform: ignore)
            // A click outside the card closes it. Go back to choosing.
            .onChange(of: state.pop) { old, new in if old == .fix, new == nil, state.fixing { agents.again(state) } }
            .onChange(of: state.privacy) { if state.privacy { agents.stop(state) } }
            .onChange(of: state.format) { if state.format != .preview { agents.stop(state) } }
        }
    }

    /// Arrow keys and Return work without clicking into the email first.
    private func listen() {
        ignore()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Esc closes the card first. The text box would keep it otherwise.
            if event.keyCode == 53, state.fixing, state.pop == .fix, event.window?.firstResponder is NSText { agents.again(state); return nil }
            guard state.fixing, state.pop == nil, state.panel == nil, event.window?.identifier?.rawValue == "main" || event.window?.title == "Mailcatcher",
                  !(event.window?.firstResponder is NSText) else { return event }
            switch event.keyCode {
            case 53: agents.stop(state)
            case 126: state.canvas.step("up")
            case 125: state.canvas.step("down")
            case 123: state.canvas.step("before")
            case 124: state.canvas.step("after")
            case 36, 76: state.canvas.step("choose")
            default: return event
            }
            return nil
        }
    }
    private func ignore() { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
}

/// Sits over the canvas, draws nothing, and tells the card where to point.
struct MacFixLayer: View {
    @Environment(MacState.self) private var state
    @Environment(MacData.self) private var data
    let message: Message
    private let agents = MacAgents.shared

    var body: some View {
        GeometryReader { canvas in
            if let draft = agents.draft, draft.message.id == message.id, state.fixing {
                let seen = draft.place.intersection(CGRect(origin: .zero, size: canvas.size)), spot = seen.isNull ? CGRect(x: canvas.size.width / 2, y: 40, width: 1, height: 1) : seen
                Color.clear.frame(width: max(1, spot.width), height: max(1, spot.height)).popAnchor(.fix).offset(x: spot.minX, y: spot.minY)
            }
        }
        .allowsHitTesting(false).accessibilityHidden(true)
        .onChange(of: state.canvas.picked) { _, part in
            guard let part, state.fixing else { return }
            Task { await agents.picked(part, message, state, data) }
        }
        .task(id: message.id) { await agents.refresh(data) }
    }
}

// MARK: The card

struct MacFixPop: View {
    @Environment(MacState.self) private var state
    @Environment(MacData.self) private var data
    @Environment(MacPersonal.self) private var personal
    @Environment(\.openSettings) private var openSettings
    @Bindable private var agents = MacAgents.shared
    @FocusState private var writing: Bool

    var body: some View {
        if let draft = agents.draft {
            let fix = draft.request, project = draft.message.project, target = agents.target(for: project), connected = agents.connected(target)
            let open = agents.detailed
            VStack(alignment: .leading, spacing: 0) {
                header(draft, fix)
                FixComment(text: $agents.comment, focused: $writing).padding(.top, 11)
                Button { agents.detailed.toggle() } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text("Sends \(FixMessage.summary(fix)).").multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        Image(systemName: "chevron.right").font(.system(size: 8.5, weight: .bold)).rotationEffect(.degrees(open ? 90 : 0))
                        Spacer(minLength: 0)
                    }
                    .type(11.5).foregroundStyle(Look.muted).contentShape(.rect)
                }
                .buttonStyle(.plain).padding(.top, 8).accessibilityHint("Shows everything that will be sent")
                if open { FixContents(draft: draft, fix: fix).padding(.top, 7) }
                HStack(spacing: 9) {
                    Text("Send to").foregroundStyle(Look.muted)
                    FixTarget(project: project)
                }
                .type(12.5).padding(.top, 11)
                if let problem = agents.problem {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle").font(.system(size: 11))
                        Text(problem).fixedSize(horizontal: false, vertical: true)
                    }
                    .type(11.5).foregroundStyle(Look.warn).padding(.top, 9)
                }
                HStack(spacing: 8) {
                    if agents.sending { Spinner(size: 13); Text("Sending").type(12).foregroundStyle(Look.muted) }
                    Spacer(minLength: 0)
                    Button("Cancel") { agents.stop(state) }.buttonStyle(.mac).disabled(agents.sending)
                    Button { Task { await agents.send(state, data, personal) } } label: {
                        if connected { Text("Send"); Text("⌘↩").type(11, .medium, tracking: 0.5).opacity(0.77) }
                        else { Text(agents.nothingConnected ? "Connect an Agent…" : "Connect \(target.title)…") }
                    }
                    .buttonStyle(.mac(primary: true)).keyboardShortcut(.return, modifiers: .command)
                    .disabled(agents.sending || connected && agents.comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(.top, 12)
            }
            .padding(14).frame(width: 372)
            .calm(.easeOut(duration: 0.2), value: open)
            .onAppear { agents.prepare(); writing = true }
            .task { await agents.loadProjects() }
            .onChange(of: agents.wantsSettings) { if agents.wantsSettings { openSettings() } }
        }
    }

    private func header(_ draft: FixDraft, _ fix: FixRequest) -> some View {
        HStack(spacing: 11) {
            RoundedRectangle(cornerRadius: 7).fill(Look.base)
                .overlay {
                    if let data = fix.picture, let image = NSImage(data: data) { Image(nsImage: image).resizable().scaledToFit().padding(2) }
                    else { Image(systemName: "eye.slash").font(.system(size: 14)).foregroundStyle(Look.hint) }
                }
                .clipShape(.rect(cornerRadius: 7)).overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(Look.buttonEdge, lineWidth: 1) }
                .frame(width: 78, height: 50).accessibilityLabel(fix.picture == nil ? "No picture" : "Picture of the part")
            VStack(alignment: .leading, spacing: 2) {
                Text(fix.selection.name).type(14, .bold, tracking: -0.15).lineLimit(2).accessibilityAddTraits(.isHeader)
                if draft.part.kind != "area" { Text("\(Int(draft.part.rect.width)) × \(Int(draft.part.rect.height))").type(11.5).foregroundStyle(Look.muted) }
            }
            Spacer(minLength: 0)
            if draft.part.kind == "element" {
                HStack(spacing: 0) {
                    IconButton("Choose a Larger Part", "chevron.up", size: 11) { state.canvas.step("up") }.disabled(draft.part.path?.isEmpty != false)
                    IconButton("Choose a Smaller Part", "chevron.down", size: 11) { state.canvas.step("down") }
                }
            }
        }
    }
}

/// Three lines, growing to six.
private struct FixComment: View {
    @Binding var text: String
    var focused: FocusState<Bool>.Binding
    var body: some View {
        Text(text.isEmpty || text.hasSuffix("\n") ? text + " " : text).type(12.5).lineLimit(3...6).opacity(0)
            .frame(maxWidth: .infinity, alignment: .topLeading).padding(.horizontal, 5)
            .overlay(alignment: .topLeading) {
                TextEditor(text: $text).font(.system(size: 12.5)).scrollContentBackground(.hidden).scrollIndicators(.never)
                    .focused(focused).accessibilityLabel("What’s wrong, and how should it look?")
            }
            .overlay(alignment: .topLeading) {
                if text.isEmpty { Text("What’s wrong, and how should it look?").type(12.5).foregroundStyle(Look.hint).padding(.leading, 5).allowsHitTesting(false).accessibilityHidden(true) }
            }
            .padding(.horizontal, 3).padding(.vertical, 6)
            .background(Look.base, in: .rect(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Look.buttonEdge, lineWidth: 1) }
            .overlay { if focused.wrappedValue { RoundedRectangle(cornerRadius: 7).stroke(Look.accent.opacity(0.5), lineWidth: 3).padding(-1.5) } }
    }
}

/// Every item that goes, from the request itself.
private struct FixContents: View {
    let draft: FixDraft
    let fix: FixRequest
    private let agents = MacAgents.shared

    var body: some View {
        let mail = fix.email, hosts = Set((mail.links ?? []).compactMap { URL(string: $0)?.host() }).sorted()
        VStack(alignment: .leading, spacing: 6) {
            ScrollView {
                Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 6) {
                    row("This part", "Its HTML, words and \(fix.selection.styles?.count ?? 0) styles")
                    row("Picture", draft.pictureStays ?? "The part and what’s around it")
                    row("Subject", mail.subject)
                    row("Sender", mail.from)
                    GridRow {
                        Text("Recipient").foregroundStyle(Look.muted)
                        Toggle(isOn: Binding(get: { draft.recipient }, set: { agents.draft?.recipient = $0 })) {
                            Text(draft.recipient ? draft.message.to : "Left out everywhere").lineLimit(1).truncationMode(.middle)
                        }
                        .toggleStyle(MacCheck())
                    }
                    row("Workstation", mail.workstation)
                    row("Environment", mail.environment)
                    row("Template", (mail.template ?? "Not named") + (mail.version.map { ", version \($0)" } ?? ""))
                    row("Run", mail.runNumber.map { "\($0)" + (mail.runName.map { " " + $0 } ?? "") } ?? mail.runName)
                    row("Links", hosts.isEmpty ? "None" : hosts.joined(separator: ", "))
                    row("Findings here", count(mail.findings?.count, "None"))
                    row("Changes here", count(mail.changes?.count, "None recently"))
                }
                .type(12).padding(.horizontal, 11).padding(.vertical, 9).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 168).background(Look.box, in: .rect(cornerRadius: 9))
            Text("The agent can also read the rest of this email\(draft.recipient ? "" : ", without the recipient’s address"). Attachments are never sent.")
                .type(11.5).foregroundStyle(Look.muted).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func count(_ number: Int?, _ none: String) -> String { number.map { $0 == 0 ? none : "\($0)" } ?? none }
    @ViewBuilder private func row(_ name: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            GridRow { Text(name).foregroundStyle(Look.muted); Text(value).lineLimit(2).truncationMode(.middle) }
        }
    }
}

private struct FixTarget: View {
    let project: String
    private let agents = MacAgents.shared
    @Environment(\.openSettings) private var openSettings
    @Environment(MacPersonal.self) private var personal

    var body: some View {
        let target = agents.target(for: project)
        Menu {
            if agents.connected(.t3), agents.projects.count > 1 {
                Menu("T3 Code") {
                    ForEach(agents.projects) { place in Button { agents.choose(place, for: project) } label: { tick(target == .t3 && agents.t3Project(for: project) == place, place.title) } }
                }
            } else { item(.t3, target) }
            item(.claude, target)
            item(.codex, target)
            Divider()
            item(.any, target)
            item(.copy, target)
            if target.tool != nil, personal.folderFor[project] != nil {
                Divider()
                Button("Change Code Folder…") { if let folder = MacAgents.askFolder(project) { personal.folderFor[project] = folder.path } }
            }
        } label: {
            HStack(spacing: 6) {
                Text(label(target)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .bold))
            }
            .font(.system(size: 12)).foregroundStyle(Look.ink).padding(.leading, 9).padding(.trailing, 7).frame(maxWidth: .infinity).frame(height: 24)
            .background(Look.button, in: .rect(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Look.buttonEdge, lineWidth: 0.5) }
            .shadow(color: .black.opacity(0.11), radius: 0.75, y: 1).contentShape(.rect(cornerRadius: 6))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).accessibilityLabel("Send to").accessibilityValue(label(target))
    }

    private func label(_ target: MacAgents.Target) -> String {
        guard agents.connected(target) else { return "\(target.title), connect…" }
        if target == .t3 { return "T3 Code, " + (agents.t3Project(for: project)?.title ?? "choose a project") }
        if target.tool != nil, let folder = personal.folderFor[project] { return "\(target.title) in \(URL(filePath: folder).lastPathComponent)" }
        return target.title
    }

    private func item(_ target: MacAgents.Target, _ now: MacAgents.Target) -> some View {
        let connected = agents.connected(target)
        return Button {
            agents.choose(target, for: project)
            if !connected { agents.wantsSettings = true; openSettings() }
        } label: { tick(now == target, connected ? target.title : "\(target.title), connect…") }
    }

    @ViewBuilder private func tick(_ on: Bool, _ title: String) -> some View {
        if on { Label(title, systemImage: "checkmark") } else { Text(title) }
    }
}

/// `.ck` and `.ck.rd`: the mock-up's checkbox and radio button.
struct MacCheck: ToggleStyle {
    var round = false
    var spacing: CGFloat = 8
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(alignment: .top, spacing: spacing) {
                RoundedRectangle(cornerRadius: round ? 7.5 : 4).fill(configuration.isOn ? Look.accent : .clear)
                    .overlay { if !configuration.isOn { RoundedRectangle(cornerRadius: round ? 7.5 : 4).strokeBorder(Look.hint, lineWidth: 1) } }
                    .overlay {
                        if configuration.isOn {
                            if round { Circle().fill(.white).frame(width: 6, height: 6) } else { Image(systemName: "checkmark").font(.system(size: 8.5, weight: .heavy)).foregroundStyle(.white) }
                        }
                    }
                    .frame(width: 15, height: 15)
                configuration.label
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

// MARK: After sending

/// The group at the top of Checks.
struct MacFixChecks: View {
    @Environment(MacState.self) private var state
    @Environment(MacData.self) private var data
    let message: Message
    private let agents = MacAgents.shared

    var body: some View {
        let fixes = agents.fixes(for: message.id)
        Group {
            if !fixes.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Fix requests (\(fixes.count))").type(12.5, .semibold).padding(.bottom, 5).accessibilityAddTraits(.isHeader)
                    ForEach(Array(fixes.enumerated()), id: \.element.id) { index, fix in FixRow(fix: fix, number: index + 1) }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 15)
            }
        }
        .task(id: message.id) { await agents.watch(data) { agents.fixes(for: message.id) } }
    }
}

private struct FixRow: View {
    @Environment(MacState.self) private var state
    @Environment(MacData.self) private var data
    @Environment(Mailbox.self) private var mailbox
    let fix: FixRequest
    let number: Int
    private let agents = MacAgents.shared

    var body: some View {
        let open = agents.showing == fix.id, newer = agents.newer(than: fix, mailbox, data)
        VStack(alignment: .leading, spacing: 0) {
            Button { agents.showing = open ? nil : fix.id; if !open { point() } } label: {
                HStack(alignment: .top, spacing: 8) {
                    Text("\(number)").font(.system(size: 10.5, weight: .bold)).foregroundStyle(.white).frame(width: 16, height: 16)
                        .background(FixStatus(fix).fill, in: .circle)
                    VStack(alignment: .leading, spacing: 2) {
                        Masked(fix.comment, holds: false).lineLimit(open ? nil : 2).multilineTextAlignment(.leading)
                        if let reply = fix.reply, !reply.isEmpty { Masked(reply, holds: false).type(11.5).foregroundStyle(Look.muted).lineLimit(open ? nil : 2).multilineTextAlignment(.leading) }
                    }
                    Spacer(minLength: 0)
                    FixPill(fix)
                }
                .type(12.5).padding(.vertical, 6).padding(.horizontal, 5).contentShape(.rect)
            }
            .buttonStyle(.plain).hoverWash(7, on: open).accessibilityLabel("Fix request \(number), \(FixStatus(fix).word)")
            if open {
                VStack(alignment: .leading, spacing: 7) {
                    Masked(fix.selection.name, holds: false).type(12, .semibold).lineLimit(2)
                    Text(FixStatus(fix).sentence(agents.threads[fix.id])).foregroundStyle(Look.muted).fixedSize(horizontal: false, vertical: true)
                    if newer != nil || agents.thread(fix) != nil { FixLinks(fix: fix, newer: newer) }
                    Button("Remove") { Task { await agents.remove(fix, data, state) } }.buttonStyle(.mac(small: true))
                }
                .type(12).padding(.vertical, 9).padding(.horizontal, 11).frame(maxWidth: .infinity, alignment: .leading).fixCard()
                .padding(.leading, 5).padding(.top, 2).padding(.bottom, 7)
                .transition(.offset(y: -8).combined(with: .opacity))
            } else if let newer {
                Button("Compare with New Email") { compare(fix, newer, state, data) }.buttonStyle(.mac(small: true)).padding(.leading, 29).padding(.bottom, 6)
            }
        }
        .calm(.easeOut(duration: 0.2), value: open)
    }

    private func point() {
        guard let path = fix.selection.path else { return }
        state.format = .preview; state.view.inbox = false; state.finding = nil
        state.marks = [MailMark(path: path)]
        state.canvas.reveal(path)
    }
}

private struct FixLinks: View {
    @Environment(MacState.self) private var state
    @Environment(MacData.self) private var data
    let fix: FixRequest
    let newer: Message?
    var body: some View {
        HStack(spacing: 7) {
            if let newer { Button("Compare with New Email") { compare(fix, newer, state, data) }.buttonStyle(.mac(small: true)) }
            if let link = MacAgents.shared.thread(fix) { Button("Open Thread") { NSWorkspace.shared.open(link) }.buttonStyle(.mac(small: true)) }
        }
    }
}

@MainActor private func compare(_ fix: FixRequest, _ newer: Message, _ state: MacState, _ data: MacData) {
    state.panel = nil; state.place = .mail
    state.compare = CompareRequest(before: fix.email.messageId, after: newer.id, title: fix.email.template ?? "Email", template: data.template(for: newer)?.id, focus: fix.selection.path)
}

private struct FixStatus {
    let fix: FixRequest
    init(_ fix: FixRequest) { self.fix = fix }
    var word: String { switch fix.status { case "working": "Working"; case "fixed": "Fixed"; case "declined": "Declined"; default: "Sent" } }
    var color: Color { switch fix.status { case "working": Look.warn; case "fixed": Look.green; case "declined": Look.muted; default: Look.accent } }
    var fill: Color { fix.status == "fixed" ? Look.dynamic(0x2B9F49, 0x2B9F49) : fix.status == "declined" ? Look.dynamic(0x64646B, 0x77777F) : Look.accent }
    private var place: String { switch fix.sent { case "t3": "T3 Code"; case "claude": "Claude Code"; case "codex": "Codex"; default: "" } }

    func sentence(_ thread: String?) -> String {
        let time = (fix.updatedAt ?? fix.createdAt)?.formatted(.relative(presentation: .named)) ?? ""
        switch fix.status {
        case "working": return "An agent is working on it, updated \(time)."
        case "fixed": return "Fixed \(time). Send a new email to check it."
        case "declined": return "The agent left this as it is, \(time)."
        default:
            if fix.sent == "copied" { return "Copied as text \(time). No agent has picked it up yet." }
            if place.isEmpty { return "Waiting for a connected agent to pick it up." }
            return "Sent to \(place) \(time)." + (thread.map { " The thread is \($0)." } ?? "")
        }
    }
}

private struct FixPill: View {
    let status: FixStatus
    init(_ fix: FixRequest) { status = FixStatus(fix) }
    var body: some View { Pill(text: status.word, color: status.color) }
}

private extension View {
    /// `.fx`
    func fixCard() -> some View { background(Look.base, in: .rect(cornerRadius: 9)).overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(Look.buttonEdge, lineWidth: 0.5) } }
}

/// Every request across projects, newest first.
struct MacFixesPanel: View {
    @Environment(MacState.self) private var state
    @Environment(MacData.self) private var data
    @Environment(Mailbox.self) private var mailbox
    private let agents = MacAgents.shared

    var body: some View {
        Panel(width: 560, height: 446, close: close) {
            HStack(spacing: 8) {
                Text("Fix Requests").type(16, .bold, tracking: -0.25).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                let open = agents.fixes.filter { !["fixed", "declined"].contains($0.status) }.count
                if open > 0 { Text("\(open) open").type(12).foregroundStyle(Look.muted) }
            }
            .padding(.horizontal, 18).padding(.top, 15).padding(.bottom, 11)
            if agents.fixes.isEmpty { empty } else {
                ScrollView {
                    LazyVStack(spacing: 0) { ForEach(agents.fixes) { fix in row(fix) } }.padding(.horizontal, 10).padding(.bottom, 10)
                }
            }
            HStack(spacing: 8) {
                Text("Requests are kept for 30 days.").type(11.5).foregroundStyle(Look.muted)
                Spacer(minLength: 0)
                Button("Done", action: close).buttonStyle(.mac(primary: true)).keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 18).padding(.vertical, 11).topEdge()
        }
        .task { await agents.watch(data) { agents.fixes } }
    }

    private func close() { state.panel = nil }

    private var empty: some View {
        VStack(spacing: 6) {
            Image(systemName: "hand.point.up.left").font(.system(size: 24)).foregroundStyle(Look.muted)
            Text("No fix requests").type(14, .bold)
            Text("Open an email, choose Fix with an Agent, then click what’s wrong.").foregroundStyle(Look.muted).multilineTextAlignment(.center)
        }
        .type(13).padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(_ fix: FixRequest) -> some View {
        let here = mailbox.messages.contains { $0.id == fix.email.messageId }, newer = agents.newer(than: fix, mailbox, data)
        return HStack(alignment: .top, spacing: 10) {
            Button { show(fix) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Masked(fix.comment, holds: false).type(13, .semibold).lineLimit(2).multilineTextAlignment(.leading)
                    HStack(spacing: 0) {
                        Masked(fix.selection.name, holds: false).lineLimit(1)
                        Text(" · \(place(fix))").lineLimit(1).layoutPriority(1)
                    }
                    .type(11.5).foregroundStyle(Look.muted)
                    if let reply = fix.reply, !reply.isEmpty { Masked(reply, holds: false).type(12).lineLimit(2).multilineTextAlignment(.leading).padding(.top, 2) }
                    if !here { Text("This email has expired. The request keeps the part and its picture.").type(11.5).foregroundStyle(Look.muted) }
                }
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
            }
            .buttonStyle(.plain).disabled(!here).accessibilityHint("Shows the part in its email")
            VStack(alignment: .trailing, spacing: 6) {
                FixPill(fix)
                HStack(spacing: 2) {
                    if let newer { IconButton("Compare with New Email", "circle.lefthalf.filled", size: 13) { compare(fix, newer, state, data) } }
                    if let link = agents.thread(fix) { IconButton("Open Thread", "arrow.up.forward.square", size: 13) { NSWorkspace.shared.open(link) } }
                    IconButton("Remove", "trash", size: 13) { Task { await agents.remove(fix, data, state) } }
                }
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 9).hoverWash(8).overlay(alignment: .bottom) { Look.edge.frame(height: 1).padding(.horizontal, 8) }
    }

    private func place(_ fix: FixRequest) -> String {
        let name = (fix.email.template.flatMap { $0.isEmpty ? nil : $0 } ?? "No template") + (fix.email.version.map { " v\($0)" } ?? "")
        return [name, mailbox.projectTitle(fix.email.project), fix.createdAt?.formatted(date: Calendar.current.isDateInToday(fix.createdAt ?? .now) ? .omitted : .abbreviated, time: .shortened) ?? ""]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func show(_ fix: FixRequest) {
        state.panel = nil
        state.open(fix.email.messageId)
        state.format = .preview; state.view.inbox = false
        state.inspect(.checks)
        agents.showing = fix.id
        if let path = fix.selection.path {
            state.marks = [MailMark(path: path)]
            Task { try? await Task.sleep(for: .milliseconds(350)); state.canvas.reveal(path) }
        }
    }
}
#endif
