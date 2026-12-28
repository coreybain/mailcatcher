#if os(macOS)
import SwiftUI

struct SearchQuery: Equatable {
    var text = ""
    var tokens: [SearchToken] = []
    var index = 0
    /// Commands only, from ⇧⌘K.
    var commands = false
    var forCommands: Bool { commands || text.hasPrefix(">") }
}

/// ⌘K and ⇧⌘K. One field for mail, filters and commands.
struct MacSearchPanel: View {
    let commands: Bool
    @Inbox private var inbox
    @State private var focus = true

    private struct Row: Identifiable {
        enum Kind { case token(SearchToken), email(MailStack), command(InboxCommand) }
        let id: String
        let group: String
        let kind: Kind
        var message: Message? { if case .email(let stack) = kind { stack.newest } else { nil } }
    }

    var body: some View {
        @Bindable var ui = inbox.state.inbox
        let query = ui.query, rows = rows(query), index = max(0, min(query.index, rows.count - 1))
        let current = rows.indices.contains(index) ? rows[index] : nil
        ZStack(alignment: .top) {
            Color.black.opacity(0.067).contentShape(.rect).onTapGesture { close() }.accessibilityHidden(true)
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: query.commands ? "chevron.right" : "magnifyingglass").font(.system(size: query.commands ? 14 : 15.5)).frame(width: 19)
                    ForEach(query.tokens, id: \.self) { token($0) }
                    InboxField(label: "Search or run a command", prompt: query.commands ? "Run a command" : "Search all mail, or type > for commands",
                               text: Binding(get: { ui.query.text }, set: { ui.query.text = $0; ui.query.index = 0 }), size: 18, focus: $focus) { key($0) }.padding(.bottom, 1)
                    Keys("esc")
                }
                .foregroundStyle(Look.muted).padding(.horizontal, 15).frame(height: 48).bottomEdge()
                HStack(spacing: 0) {
                    list(rows, index)
                    if let message = current?.message { MailThumbnail(id: message.id).frame(width: 226, height: 318, alignment: .topLeading).background(Look.bar).clipped().leadingEdge() }
                }
                .frame(height: current?.message == nil ? nil : 318).frame(maxHeight: current?.message == nil ? 342 : 318).fixedSize(horizontal: false, vertical: current?.message == nil)
                HStack(spacing: 16) {
                    Text("↑↓ Move"); Text("↩ Open")
                    if !query.commands { Text("⇥ Add filter") }
                    Spacer(minLength: 0)
                    Text(query.commands ? "⌫ Back to search" : "> Commands")
                }
                .type(11.5).foregroundStyle(Look.muted).padding(.horizontal, 14).frame(height: 30).topEdge().accessibilityHidden(true)
            }
            .frame(width: 640).background(Look.pop.opacity(0.97)).background(.ultraThinMaterial).clipShape(.rect(cornerRadius: 15))
            .overlay { RoundedRectangle(cornerRadius: 15).strokeBorder(Look.buttonEdge, lineWidth: 0.5) }
            .shadow(color: .black.opacity(0.4), radius: 35, y: 24).padding(.top, 64)
            .transition(.offset(y: -14).combined(with: .opacity))
        }
        .onExitCommand { close() }.accessibilityAddTraits(.isModal)
        .onChange(of: commands, initial: true) { _, commands in ui.query.commands = commands; focus = true }
        .onDisappear { ui.query = SearchQuery() }
    }

    private func close() { inbox.state.panel = nil }

    // MARK: Rows

    private func rows(_ query: SearchQuery) -> [Row] {
        let typed = query.text.trimmingCharacters(in: CharacterSet(charactersIn: "> ")), palette = inbox.palette
        func matching(_ list: [InboxCommand]) -> [InboxCommand] {
            let words = typed.split(separator: " ")
            return list.filter { command in words.allSatisfy { command.title.localizedStandardContains($0) } }
        }
        func command(_ command: InboxCommand) -> Row { Row(id: "command:" + command.id, group: "Commands", kind: .command(command)) }
        if query.forCommands { return matching(palette).filter { !typed.isEmpty || $0.listed }.map(command) }

        let context = inbox.context, narrowed = !typed.isEmpty || !query.tokens.isEmpty
        var rows = SearchToken.offers(for: typed, chosen: query.tokens, stations: inbox.mailbox.stations, projects: inbox.projects, context)
            .map { Row(id: "token:\($0)", group: "Filter by", kind: .token($0)) }
        let found = inbox.all.filter { message in query.tokens.allSatisfy { $0.matches(message, context) } && InboxRules.contains(message, typed, context) }
        rows += Stacks.group(found, stacking: inbox.state.stacking).prefix(narrowed ? 6 : 4).map { Row(id: "email:" + $0.newest.id, group: narrowed ? "Emails" : "Recent", kind: .email($0)) }
        if !typed.isEmpty { rows += matching(palette).prefix(2).map(command) }
        return rows
    }

    private func list(_ rows: [Row], _ index: Int) -> some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { n, row in
                        if n == 0 || rows[n - 1].group != row.group {
                            Text(row.group).type(11, .semibold).foregroundStyle(Look.hint).frame(height: 15).padding(.horizontal, 9).padding(.top, 7).padding(.bottom, 3).accessibilityAddTraits(.isHeader)
                        }
                        Button { run(row) } label: { face(row, on: n == index) }
                            .buttonStyle(.plain).id(row.id).accessibilityAddTraits(n == index ? .isSelected : [])
                    }
                    if rows.isEmpty { Text("No matches").foregroundStyle(Look.muted).padding(20).frame(maxWidth: .infinity) }
                }
                .padding(6)
            }
            .scrollIndicators(.never)
            .onChange(of: index) { if rows.indices.contains(index) { scroll.scrollTo(rows[index].id) } }
        }
    }

    private func face(_ row: Row, on: Bool) -> some View {
        HStack(spacing: 10) {
            switch row.kind {
            case .token(let token):
                tokenIcon(token, size: 17, tint: on ? .white : Look.muted)
                switch token {
                case .station(let name): Text("Workstation \(Text(name).fontWeight(.medium))")
                case .project(let name): Text("Project \(Text(inbox.mailbox.projectTitle(name)).fontWeight(.medium))")
                case .pdf: Text("Has a \(Text("PDF").fontWeight(.medium))")
                }
                Spacer(minLength: 0)
                Text("⇥").type(11, .medium).foregroundStyle(on ? .white : Look.hint)
            case .email(let stack):
                let message = stack.newest
                InboxProjectIcon(project: message.project, size: 17, tint: on ? .white : Look.muted)
                VStack(alignment: .leading, spacing: 0) {
                    Text(inbox.subject(message)).fontWeight(.medium).frame(height: 16)
                    Text("\(inbox.mailbox.projectTitle(message.project)) · \(inbox.mailbox.stationTitle(message.workstation)) · \(InboxActions.when(message.capturedAt))\(stack.many ? " · \(stack.messages.count) emails" : "")")
                        .font(.system(size: 11.5)).foregroundStyle(on ? .white : Look.muted).frame(height: 16)
                }
                Spacer(minLength: 0)
            case .command(let command):
                Image(systemName: command.symbol).font(.system(size: 13.5)).foregroundStyle(on ? .white : Look.muted).frame(width: 17)
                Text(command.title).fontWeight(.medium).padding(.bottom, 1)
                Spacer(minLength: 0)
                if !command.keys.isEmpty { Text(command.keys).type(11, .medium, tracking: 0.5).foregroundStyle(on ? .white : Look.hint) }
            }
        }
        .lineLimit(1).foregroundStyle(on ? .white : Look.ink).padding(.horizontal, 9).padding(.vertical, 5).frame(minHeight: 33)
        .background(on ? Look.accent : .clear, in: .rect(cornerRadius: 8)).contentShape(.rect)
    }

    private func token(_ token: SearchToken) -> some View {
        HStack(spacing: 5) {
            tokenIcon(token, size: 14, tint: Look.blue)
            switch token {
            case .station(let name): Text(name)
            case .project(let name): Text(inbox.mailbox.projectTitle(name))
            case .pdf: Text("Has a PDF")
            }
        }
        .type(13, .medium).foregroundStyle(Look.blue).padding(.horizontal, 8).frame(height: 25).background(Look.selection, in: .rect(cornerRadius: 7)).fixedSize()
        .transition(.scale(scale: 0.965).combined(with: .opacity))
    }

    @ViewBuilder private func tokenIcon(_ token: SearchToken, size: CGFloat, tint: Color) -> some View {
        switch token {
        case .station(let name): Image(systemName: stationGlyph(name)).font(.system(size: size * 0.75)).foregroundStyle(tint).frame(width: size)
        case .project(let name): InboxProjectIcon(project: name, size: size, tint: tint)
        case .pdf: Image(systemName: "paperclip").font(.system(size: size * 0.8)).foregroundStyle(tint).frame(width: size)
        }
    }

    // MARK: Keyboard

    private func run(_ row: Row) {
        let ui = inbox.state.inbox
        switch row.kind {
        case .token(let token):
            ui.query.tokens.append(token)
            ui.query.text = ""
            ui.query.index = 0
            focus = true
        case .email(let stack):
            close()
            inbox.reveal(stack.newest.id)
        case .command(let command):
            close()
            command.run()
        }
    }

    private func key(_ selector: Selector) -> Bool {
        let ui = inbox.state.inbox, rows = rows(ui.query), index = max(0, min(ui.query.index, rows.count - 1))
        switch selector {
        case #selector(NSResponder.moveDown(_:)): ui.query.index = min(rows.count - 1, index + 1)
        case #selector(NSResponder.moveUp(_:)): ui.query.index = max(0, index - 1)
        case #selector(NSResponder.insertNewline(_:)): if rows.indices.contains(index) { run(rows[index]) }
        case #selector(NSResponder.insertTab(_:)):
            // Tab takes the filter on offer, wherever the highlight is.
            if let offer = rows.first(where: { if case .token = $0.kind { true } else { false } }) { run(offer) }
        case #selector(NSResponder.insertBacktab(_:)): break
        case #selector(NSResponder.deleteBackward(_:)):
            guard ui.query.text.isEmpty else { return false }
            if ui.query.tokens.popLast() == nil { ui.query.commands = false }
        case #selector(NSResponder.cancelOperation(_:)): close()
        default: return false
        }
        return true
    }
}

/// `.ckp`: the email as it looks on a wide screen, at two fifths of the size.
struct MailThumbnail: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacState.self) private var state
    @State private var canvas = CanvasController()
    @State private var html = ""
    @State private var styles: MailStyles?
    let id: String

    var body: some View {
        // Drawn at full size and then shrunk. Page zoom would keep small text
        // readable, which changes how the email wraps.
        MailCanvas(html: html, styles: styles, style: CanvasStyle(privacy: state.privacy), controller: canvas)
            .frame(width: 565, height: min(795, max(1, canvas.height))).scaleEffect(0.4, anchor: .topLeading)
            .frame(width: 226, height: min(318, max(1, canvas.height * 0.4)), alignment: .topLeading)
            .allowsHitTesting(false).accessibilityHidden(true)
            .task(id: id) {
                // Quick arrowing shouldn't fetch every email on the way.
                if !html.isEmpty { try? await Task.sleep(for: .milliseconds(80)) }
                guard !Task.isCancelled, let message = try? await mailbox.message(id), !Task.isCancelled else { return }
                styles = message.styles
                html = message.html.isEmpty ? "<pre style=\"white-space:pre-wrap;padding:22px;font:14px -apple-system\">" + message.text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;") + "</pre>" : message.html
            }
    }
}
#endif
