#if os(macOS)
import SwiftUI

/// The open email: toolbar, subject, View As, the email itself and its actions.
struct MacReader: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacData.self) private var data
    @Environment(MacState.self) private var state
    @Environment(MacPersonal.self) private var personal
    @State private var mail = OpenMail()
    @State private var history = ChangeHistory()

    var body: some View {
        let open = mail.message(state.selection, mailbox)
        VStack(spacing: 0) {
            if let open {
                ReaderToolbar(message: open.message, complete: open.complete)
                ReaderSubjectRow(message: open.message, version: version, changes: history.live(state, data).count)
                if let star = personal.stars[open.message.id], !star.note.isEmpty { ReaderNote(star: star) }
                MacFixStrip()
                if open.complete {
                    // Remote pictures need the service that has the email. A
                    // version from a template's history no longer has one.
                    PreviewImages(message: open.message, anchor: open.message.id, active: state.format == .preview && version == nil) { shown, images in
                        if state.view.on, state.format == .preview { ViewAsStrip().transition(.offset(y: -8).combined(with: .opacity)) }
                        content(shown).frame(maxWidth: .infinity, maxHeight: .infinity)
                        ReaderNewerCode(message: open.message)
                        ReaderActions(message: open.message, images: images)
                    }
                    .calm(.easeOut(duration: 0.22), value: state.view.on)
                } else { waiting }
            } else {
                HStack { Spacer() }.frame(height: 48).background(WindowDrag()).bottomEdge()
                Text(state.selection == nil || mail.failure == nil ? "Select an email" : mail.failure ?? "").foregroundStyle(Look.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .sheet(isPresented: Binding { state.tagging != nil && state.tagging == open?.message.id } set: { if !$0 { state.tagging = nil } }) {
            if let message = open?.message { TagEditor(message: message) }
        }
        .task(id: mail.request(state.selection, mailbox)) { await mail.load(state.selection, data) }
        .task(id: history.request(open?.message, version: version, state, data)) { await history.load(open?.message, version: version, state, data) }
    }

    /// Set when this is a version opened from its template.
    private var version: Int? {
        guard let source = state.selection, OpenMail.isVersion(source) else { return nil }
        return source.split(separator: ":").last.flatMap { Int($0) }
    }

    @ViewBuilder private var waiting: some View {
        if let failure = mail.failure {
            VStack(spacing: 10) {
                Image(systemName: "envelope.badge").font(.system(size: 26)).foregroundStyle(Look.muted)
                Text("Couldn’t load this email").type(14, .bold)
                Text(failure).foregroundStyle(Look.muted).multilineTextAlignment(.center)
                Button("Try Again") { Task { await mail.load(state.selection, data) } }.buttonStyle(.mac)
            }
            .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            // Most mail is here before a spinner would be worth showing.
            Color.clear.overlay { Spinner().modifier(Late()) }
        }
    }

    @ViewBuilder private func content(_ message: Message) -> some View {
        switch state.format {
        case .preview:
            if state.view.on, state.view.inbox {
                if state.privacy { HiddenContent("Inbox preview").background(Look.bar) } else { MacInboxLook(message: message) }
            } else if message.page.isEmpty {
                empty("This email has no readable body.", "Choose Source to see the original message.")
            } else { MailStage(message: message) }
        case .text:
            if state.privacy { HiddenContent("Text") } else if message.text.isEmpty { empty("This email has no plain-text part.", nil) } else { TextPane(text: message.text, label: "Plain text") }
        case .source:
            if state.privacy { HiddenContent("Source") } else { TextPane(text: message.source, label: "Source") }
        }
    }

    private func empty(_ title: String, _ detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
            if let detail { Text(detail).foregroundStyle(Look.muted) }
            Spacer(minLength: 0)
        }
        .font(.system(size: 11.5, design: .monospaced)).lineSpacing(4).padding(.horizontal, 16).padding(.vertical, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct Late: ViewModifier {
    @State private var shown = false
    func body(content: Content) -> some View {
        content.opacity(shown ? 1 : 0).task { try? await Task.sleep(for: .milliseconds(350)); shown = true }
    }
}

// MARK: Toolbar

/// `.tb`
private struct ReaderToolbar: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacData.self) private var data
    @Environment(MacState.self) private var state
    @Environment(MacPersonal.self) private var personal
    @Environment(\.colorScheme) private var scheme
    @Inbox private var inbox
    let message: Message
    let complete: Bool

    var body: some View {
        @Bindable var state = state
        let wide = state.mainWidth >= 520, starred = personal.stars[message.id] != nil
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Text(mailbox.projectTitle(message.project)).type(14.5, .bold, tracking: -0.2).lineLimit(1)
                    if state.environmentColors { environment }
                }
                .frame(height: 19.5)
                HStack(spacing: 0) {
                    Text("To ")
                    Masked(Message.addresses(in: message.to)).truncationMode(.middle)
                    Text(" · \(ReaderTime.short(message.capturedAt))").layoutPriority(1)
                }
                .type(11.5).foregroundStyle(Look.muted).lineLimit(1).frame(height: 15.5)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if wide {
                Segments(items: MessageFormat.allCases.map { .init(value: $0, title: $0.rawValue) }, selection: Binding { state.format } set: { choose($0) })
            }
            HStack(spacing: 0) {
                if !wide { IconButton("Display", "textformat.size", on: state.format != .preview) { state.pop = state.pop == .display ? nil : .display }.popAnchor(.display) }
                if state.privacy {
                    Button { state.privacy = false } label: { Pill(text: wide ? "Privacy Mode" : "", symbol: "eye.slash", color: Look.dynamic(0x6A4BD8, 0x6A4BD8)) }
                        .buttonStyle(.plain).help("Turn Off Privacy Mode").accessibilityLabel("Privacy Mode is on. Turn it off")
                        .padding(.horizontal, wide ? 0 : 2)
                }
                if wide { ReaderMore(message: message, complete: complete) }
                IconButton("Star", "star", tint: starred ? Look.star : nil, size: 13.5) { inbox.star(message) }.popAnchor(.star)
                    .accessibilityValue(starred ? "Starred" : "")
                IconButton("View As", "laptopcomputer.and.iphone", on: state.view.on, size: 12) { state.format = .preview; inbox.toggleViewAs() }
                MacFixButton()
                IconButton("Inspector", "info.circle", on: state.inspector != nil, size: 14) { state.inspect(state.inspector == nil ? .checks : nil) }
            }
        }
        .padding(.leading, 16).padding(.trailing, 12).padding(.bottom, 1).frame(height: 48).background(WindowDrag()).bottomEdge()
    }

    private var environment: some View {
        let place = data.environment(of: message)
        return Button { state.pop = state.pop == .environment ? nil : .environment } label: {
            Pill(text: place.name, color: data.color(of: place.name)).contentShape(.rect)
        }
        .buttonStyle(.plain).popAnchor(.environment).accessibilityLabel("Environment, \(place.name)").help("Why this environment")
    }

    private func choose(_ format: MessageFormat) {
        state.format = format
        state.marks = []; state.finding = nil; state.change = nil
    }
}

// MARK: Subject

/// `.subj`
private struct ReaderSubjectRow: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacData.self) private var data
    @Environment(MacState.self) private var state
    @Environment(MacPersonal.self) private var personal
    @Inbox private var inbox
    let message: Message
    let version: Int?
    let changes: Int

    var body: some View {
        let wide = state.mainWidth >= 520
        let layout = wide ? AnyLayout(HStackLayout(spacing: 14)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
        HStack(spacing: 12) {
            Balanced {
                heading.lineLimit(3).textSelection(.enabled)
                heading.hidden().accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, alignment: .leading).accessibilityAddTraits(.isHeader)
            layout { chips }.fixedSize().offset(y: -1)
        }
        .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 11).frame(minHeight: 46).bottomEdge()
    }

    private var heading: some View {
        Text(inbox.subject(message)).type(18.5, .bold, tracking: -0.4).lineSpacing(1).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var chips: some View {
        let burst = Stacks.burst(around: message, in: mailbox.messages, separate: personal.separate)
        let errors = message.issues.filter { $0.severity == "error" }.count, warnings = message.issues.count - errors
        if burst != nil { ReaderChip(text: "Possible duplicate", symbol: "square.3.layers.3d", color: Look.warn) { state.inspect(.checks) } }
        if errors > 0 {
            ReaderChip(text: errors == 1 ? "1 error" : "\(errors) errors", symbol: "exclamationmark.octagon", color: Look.red) { state.inspect(.checks) }
        } else if warnings > 0 {
            ReaderChip(text: warnings == 1 ? "1 warning" : "\(warnings) warnings", symbol: "exclamationmark.triangle", color: Look.warn) { state.inspect(.checks) }
        } else if burst == nil {
            if (message.findings ?? []).contains(where: { $0.severity == "passed" }) {
                ReaderChip(text: "Checks passed", symbol: "checkmark", color: Look.green) { state.inspect(.checks) }
            } else { ReaderChip(text: "Not checked", symbol: "questionmark.circle") { state.inspect(.checks) } }
        }
        if let version {
            ReaderChip(text: "Version \(version)", symbol: "square.3.layers.3d") {
                let id = state.selection?.split(separator: ":").dropFirst().first.map(String.init)
                state.go(.templates); state.template = id
            }
        }
        if changes > 0, burst == nil {
            ReaderChip(text: changes == 1 ? "1 change" : "\(changes) changes", symbol: "plusminus") { state.inspect(.changes) }
        }
    }
}

/// `.note`
private struct ReaderNote: View {
    let star: Star
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "star").font(.system(size: 12)).foregroundStyle(Look.star)
            Masked(star.note).foregroundStyle(Look.ink).frame(maxWidth: .infinity, alignment: .leading)
            Text(star.collections.joined(separator: ", "))
        }
        .type(12).lineLimit(1).foregroundStyle(Look.muted).padding(.horizontal, 16).padding(.vertical, 6).frame(minHeight: 29).bottomEdge()
        .accessibilityElement(children: .combine)
    }
}

// MARK: Actions

/// `.newer`: offered, never swapped in.
private struct ReaderNewerCode: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacState.self) private var state
    let message: Message
    var body: some View {
        let newer = Stacks.newerCode(than: message, in: mailbox.messages)
        Group {
            if let newer {
                HStack(spacing: 8) {
                    Circle().fill(Look.accent).frame(width: 6, height: 6).accessibilityHidden(true)
                    HStack(spacing: 0) {
                        Text("A newer code for ")
                        Masked(Message.addresses(in: newer.to))
                        Text(" arrived at \(newer.capturedAt.formatted(date: .omitted, time: .shortened))")
                    }
                    .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    Button("Show It") { state.open(newer.id) }.buttonStyle(.mac(small: true))
                }
                .type(12).padding(.horizontal, 14).padding(.vertical, 7).background(Look.wash).topEdge()
                .transition(.offset(y: 10).combined(with: .opacity))
            }
        }
        .calm(.easeOut(duration: 0.3), value: newer?.id)
    }
}

/// `.bot`: the code when there is one, or the usual copy, files and links.
private struct ReaderActions: View {
    @Environment(MacState.self) private var state
    @Inbox private var inbox
    let message: Message
    let images: ImageOptions?
    @State private var copied = false

    var body: some View {
        if let code = message.action?.code { signIn(code) } else { usual }
    }

    private var usual: some View {
        HStack(spacing: 12) {
            Button(action: copy) { label(copied ? "Copied" : copyTitle, copied ? "checkmark" : "square.on.square", 6) }.buttonStyle(.plain)
            Spacer(minLength: 0)
            extras
            if !message.addresses.isEmpty {
                Button(action: links) { label(message.addresses.count == 1 ? "1 link" : "\(message.addresses.count) links", "link", 5) }
                    .buttonStyle(.plain).popAnchor(.link)
            }
        }
        .type(12.5).foregroundStyle(Look.muted).padding(.horizontal, 14).frame(height: 40).topEdge()
        .task(id: copied) { if copied { try? await Task.sleep(for: .seconds(1.8)); copied = false } }
        .onChange(of: message.id) { copied = false }
    }

    @ViewBuilder private var extras: some View {
        let files = InboxRules.files(message).count
        if let images { images.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).foregroundStyle(Look.muted) }
        if files > 0 {
            Button { inbox.files(message) } label: { label(files == 1 ? "1 file" : "\(files) files", "paperclip", 5) }.buttonStyle(.plain)
        }
    }

    private func signIn(_ code: String) -> some View {
        let wide = state.mainWidth >= 520, narrow = state.mainWidth < 470
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: narrow ? 8 : 12) {
                Masked(Message.spaced(code)).font(.heavy650(23, digits: true)).tracking(1.5).lineLimit(1).fixedSize().frame(height: 26)
                    .frame(maxWidth: narrow ? .infinity : nil, alignment: .leading)
                if !narrow {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Sign-in code").type(11.5, .semibold).frame(height: 15.5)
                        caption
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                extras.type(12.5).foregroundStyle(Look.muted)
                if !message.addresses.isEmpty { Button("Open Link…", action: links).buttonStyle(.mac).popAnchor(.link) }
                Button { state.copyCode(code, from: message.id) } label: {
                    if state.copied == message.id { Label("Copied", systemImage: "checkmark") } else {
                        Text("Copy Code")
                        if wide { Text("⇧⌘C").type(12.5, .medium, tracking: 0.5).opacity(0.77) }
                    }
                }
                .buttonStyle(.mac(primary: true)).accessibilityLabel(state.copied == message.id ? "Copied" : "Copy Code")
            }
            if narrow { caption }
        }
        .padding(.horizontal, 14).padding(.vertical, narrow ? 8 : 9)
        .background { Look.base.overlay(Look.accent.opacity(0.05)) }.topEdge()
    }

    private var caption: some View {
        HStack(spacing: 0) {
            Text("Captured \(ReaderTime.short(message.capturedAt)) for ")
            Masked(Message.addresses(in: message.to))
        }
        .type(11.5).foregroundStyle(Look.muted).lineLimit(1).frame(height: 15.5)
    }

    private func label(_ title: String, _ symbol: String, _ gap: CGFloat) -> some View {
        HStack(spacing: gap) { Image(systemName: symbol).font(.system(size: 12.5)).frame(width: 15); Text(title) }.fixedSize().contentShape(.rect)
    }

    private func links() { state.pop = state.pop == .link ? nil : .link }

    private var copyTitle: String {
        if let reference = message.quoted { return state.privacy ? "Copy reference" : "Copy \(reference)" }
        return message.to.isEmpty ? "Copy ID" : "Copy recipient"
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(message.quoted ?? (message.to.isEmpty ? message.id : Message.addresses(in: message.to)), forType: .string)
        copied = true
    }
}
#endif
