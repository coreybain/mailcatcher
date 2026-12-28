#if os(macOS)
import SwiftUI

struct MacListColumn: View {
    let showSettings: (SettingsPage) -> Void
    @Inbox private var inbox
    @Environment(\.accessibilityReduceMotion) private var reduce
    @FocusState private var focused: Bool
    /// Where a Shift-click or Shift-arrow selection started.
    @State private var anchor: String?
    @State private var known = Set<String>()
    @State private var arrived = Set<String>()
    @State private var top: String?

    var body: some View {
        @Bindable var commands = inbox.commands
        let state = inbox.state, list = inbox.visible, stacks = Stacks.group(list, stacking: state.stacking)
        VStack(spacing: 0) {
            ListHeader(count: list.count)
            if let suggestion { SuggestionRow(suggestion: suggestion) }
            if list.isEmpty { EmptyInbox(showSettings: showSettings).frame(maxHeight: .infinity, alignment: .top) } else { rows(stacks) }
        }
        .popover(item: $commands.menuAssignment) { AssignmentPopover(commands: inbox.commands, draft: $0).environment(inbox.mailbox) }
        .onChange(of: state.scope, initial: true) { _, scope in inbox.enter(scope); takeKeyboard() }
        // A field in a card or panel took the keyboard and has now gone.
        .onChange(of: state.covered) { _, covered in if !covered { takeKeyboard() } }
        .onChange(of: state.inbox.browsing) { _, wanted in if wanted { state.inbox.browsing = false; takeKeyboard() } }
        .onChange(of: state.selection, initial: true) { _, id in
            guard let id else { return }
            if !state.selected.contains(id) { state.selected = [id] }
            if !inbox.mailbox.projectLibrary.readIDs.contains(id) { inbox.markRead([id], true) }
        }
        .onChange(of: inbox.mailbox.messages.map(\.id), initial: true) { old, ids in mailChanged(old, ids) }
        .accessibilityElement(children: .contain).accessibilityLabel("Emails")
    }

    private var suggestion: ProjectSuggestion? {
        guard inbox.state.scope == .project("Unsorted"), let rules = inbox.mailbox.projectRules, inbox.mailbox.projectOptions != nil else { return nil }
        return .next(in: inbox.all, rules: rules, options: inbox.mailbox.projectOptions ?? [:], hidden: inbox.personal.hiddenSuggestions)
    }

    private func mailChanged(_ old: [String], _ ids: [String]) {
        let state = inbox.state, present = Set(ids)
        state.selected.formIntersection(present)
        if let selection = state.selection, !present.contains(selection) { state.open(nil) }
        // The first mail this window sees, not every time mail arrives.
        if known.isEmpty, state.selection == nil { inbox.selectFirst() }
        if !known.isEmpty { arrived = present.subtracting(known) }
        known = present
    }

    // MARK: Rows

    private func rows(_ stacks: [MailStack]) -> some View {
        let state = inbox.state, separate = inbox.personal.separate
        return ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    // One flat list. A row that kept its identity while its
                    // section changed was left showing its old stack.
                    ForEach(lines(stacks)) { line in
                        switch line {
                        case .heading(let title):
                            Text(title).type(11, .semibold).foregroundStyle(Look.hint).frame(height: 15).padding(.horizontal, 9).padding(.top, 10).padding(.bottom, 4).accessibilityAddTraits(.isHeader)
                        case .stack(let stack):
                            StackRows(stack: stack, bursts: Stacks.bursts(in: stack.messages, separate: separate), open: open(stack), pick: { pick($0, stacks); takeKeyboard() }, toggle: { toggle(stack); takeKeyboard() })
                                .transition(stack.messages.contains { arrived.contains($0.id) } && !reduce ? .offset(y: -16).combined(with: .opacity) : .opacity)
                        }
                    }
                }
                .scrollTargetLayout().padding(.horizontal, 7).padding(.bottom, 10)
                .calm(.timingCurve(0.2, 0.8, 0.2, 1, duration: 0.5), value: stacks.map(\.id))
            }
            .scrollPosition(id: $top, anchor: .top)
            .focusable().focused($focused).focusEffectDisabled()
            .focusedValue(\.mailList, true)
            .onKeyPress(phases: [.down, .repeat]) { press($0, stacks) }
            .onChange(of: state.selection) { _, id in
                guard let id, let stack = stacks.first(where: { $0.messages.contains { $0.id == id } }) else { return }
                scroll.scrollTo(open(stack) ? id : stack.id)
            }
        }
    }

    private enum Line: Identifiable {
        case heading(String), stack(MailStack)
        var id: String { switch self { case .heading(let title): "heading:" + title; case .stack(let stack): stack.id } }
    }

    /// Starred shows its collections. Other places have no headings.
    private func lines(_ stacks: [MailStack]) -> [Line] {
        guard inbox.state.scope == .starred else { return stacks.map(Line.stack) }
        let stars = inbox.personal.stars
        var order = [String](), groups = [String: [MailStack]]()
        for stack in stacks {
            let names = Set(stack.messages.flatMap { stars[$0.id]?.collections ?? [] })
            let title = names.isEmpty ? "No collection" : inbox.personal.collections.filter(names.contains).joined(separator: " · ")
            if groups[title] == nil { order.append(title) }
            groups[title, default: []].append(stack)
        }
        return order.flatMap { title in [.heading(title)] + (groups[title] ?? []).map(Line.stack) }
    }

    private func open(_ stack: MailStack) -> Bool { stack.many && inbox.state.expanded.contains(stack.id) }

    private func toggle(_ stack: MailStack) {
        withAnimation(reduce ? nil : .easeOut(duration: 0.24)) {
            if inbox.state.expanded.remove(stack.id) == nil { inbox.state.expanded.insert(stack.id) }
        }
    }

    /// SwiftUI's focus can't take the keyboard from a text field or the email
    /// itself, which belong to AppKit, so ask the window first.
    private func takeKeyboard() {
        guard !inbox.state.inbox.finding, !inbox.state.covered, inbox.state.inbox.project == nil else { return }
        NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true }?.makeFirstResponder(nil)
        focused = false
        DispatchQueue.main.async { focused = true }
    }

    /// The emails someone can step through, in the order they show.
    private func steps(_ stacks: [MailStack]) -> [String] {
        lines(stacks).flatMap { line -> [String] in
            guard case .stack(let stack) = line else { return [] }
            return open(stack) ? stack.messages.map(\.id) : [stack.newest.id]
        }
    }

    private func pick(_ id: String, _ stacks: [MailStack], extend: Bool? = nil) {
        let state = inbox.state, flags = NSEvent.modifierFlags
        if flags.contains(.command), extend == nil {
            var next = state.selected
            if next.remove(id) == nil { next.insert(id) }
            // Keep the open email while others join or leave the selection.
            if !next.contains(state.selection ?? "") || next.isEmpty { state.open(next.first) }
            state.selected = next
            anchor = id
        } else if extend ?? flags.contains(.shift), let from = anchor ?? state.selection {
            let order = steps(stacks)
            guard let a = order.firstIndex(of: from), let b = order.firstIndex(of: id) else { return state.open(id) }
            state.open(id)
            state.selected = Set(order[min(a, b)...max(a, b)])
            anchor = from
        } else {
            state.open(id)
            anchor = id
        }
    }

    /// Only runs while the list has the keyboard, so typing is never affected.
    private func press(_ key: KeyPress, _ stacks: [MailStack]) -> KeyPress.Result {
        let state = inbox.state
        guard !state.covered, key.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
        let order = steps(stacks), at = order.firstIndex(of: state.selection ?? "")
        let stack = stacks.first { $0.messages.contains { $0.id == state.selection } }
        switch key.key {
        case .upArrow, .downArrow:
            guard !order.isEmpty else { return .handled }
            // An email inside a closed stack counts as that stack's row.
            let from = at ?? order.firstIndex(of: stack?.newest.id ?? "") ?? -1
            let to = max(0, min(order.count - 1, from + (key.key == .downArrow ? 1 : -1)))
            pick(order[to], stacks, extend: key.modifiers.contains(.shift))
        case .home: if let first = order.first { pick(first, stacks, extend: false) }
        case .end: if let last = order.last { pick(last, stacks, extend: false) }
        case .rightArrow, .leftArrow:
            guard let stack, stack.many, open(stack) != (key.key == .rightArrow) else { return .handled }
            toggle(stack)
        case .return: if let stack, stack.many { toggle(stack) }
        case .space:
            guard key.phase == .down, let message = inbox.open else { return .ignored }
            inbox.files(message)
        case .delete, .deleteForward, KeyEquivalent("\u{7F}"):
            guard key.phase == .down, let selection = state.selection else { return .ignored }
            inbox.trash(state.selected.contains(selection) ? state.selected : [selection])
        case .escape:
            guard state.selected.count > 1, let selection = state.selection else { return .ignored }
            state.selected = [selection]
        default: return .ignored
        }
        return .handled
    }
}

/// Set while the list has the keyboard, so Delete can appear in the menu
/// without taking the key away from text fields.
private struct MailListKey: FocusedValueKey { typealias Value = Bool }
extension FocusedValues { var mailList: Bool? { get { self[MailListKey.self] } set { self[MailListKey.self] = newValue } } }

// MARK: Header

private struct ListHeader: View {
    @Inbox private var inbox
    let count: Int

    var body: some View {
        @Bindable var state = inbox.state
        @Bindable var ui = inbox.state.inbox
        VStack(alignment: .leading, spacing: 0) {
            // Level with the window's own buttons, which don't move.
            if !state.showsSidebar { WindowControlsRow(height: 34).padding(.leading, -6).padding(.top, -10).padding(.bottom, 14) }
            HStack(spacing: 6) {
                title.type(21, .bold, tracking: -0.5).lineLimit(1).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                FilterMenu()
            }
            .frame(height: 26).background(WindowDrag())
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 12.5)).frame(width: 15)
                InboxField(label: "Search this inbox", prompt: "Search", text: $state.search, focus: $ui.finding) { selector in
                    switch selector {
                    case #selector(NSResponder.cancelOperation(_:)): if state.search.isEmpty { ui.browsing = true } else { state.search = "" }
                    case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.insertNewline(_:)): ui.browsing = true
                    default: return false
                    }
                    return true
                }
                if state.search.isEmpty { Keys("⌘F") } else {
                    Button { state.search = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 12)).contentShape(.rect) }
                        .buttonStyle(.plain).accessibilityLabel("Clear Search").help("Clear search")
                }
            }
            .foregroundStyle(Look.hint).padding(.horizontal, 8).frame(height: 29).background(Look.wash, in: .rect(cornerRadius: 7))
            .contentShape(.rect).onTapGesture { ui.finding = true }.padding(.top, 8)
            if !state.search.isEmpty || inbox.filtering {
                HStack(spacing: 8) {
                    Text(summary).lineLimit(1).help(summary)
                    Spacer(minLength: 0)
                    if state.search.isEmpty { Button("Clear") { inbox.clearFilters() }.buttonStyle(.macLink(11.5)) }
                    else { Button("Save as Smart Folder") { inbox.saveSearch() }.buttonStyle(.macLink(11.5)).fixedSize() }
                }
                .type(11.5).foregroundStyle(Look.muted).frame(height: 17.5).padding(.top, 8)
            }
        }
        .padding(.top, 13).padding(.horizontal, 14).padding(.bottom, 9)
    }

    @ViewBuilder private var title: some View {
        switch inbox.state.scope {
        case .inbox: Text("Inbox")
        case .starred: Text("Starred")
        case .project(let name): Text(inbox.mailbox.projectTitle(name))
        case .station(let name): Text(name)
        case .folder(let id):
            let folder = inbox.personal.folders.first { $0.id == id }
            if folder?.search != nil { Masked(folder?.name ?? "") } else { Text(folder?.name ?? "Smart folder") }
        }
    }

    private var summary: String {
        let state = inbox.state, filters = state.inbox.filters
        var parts = ["\(count) \(count == 1 ? "email" : "emails")"]
        switch filters.run {
        case nil: break
        case .ordinary: parts.append("Ordinary mail")
        case .test(let station, let id): parts.append("\(inbox.mailbox.stationTitle(station)) run \(id.prefix(8))")
        }
        if state.unreadOnly { parts.append("Unread") }
        if state.issuesOnly { parts.append("Issues") }
        if filters.saved { parts.append("Saved") }
        parts += [filters.environment, filters.station].filter { !$0.isEmpty } + filters.tags.sorted()
        return parts.joined(separator: " · ")
    }
}

private struct FilterMenu: View {
    @Inbox private var inbox

    var body: some View {
        @Bindable var state = inbox.state
        @Bindable var ui = inbox.state.inbox
        let on = inbox.filtering
        Menu {
            Toggle("Stack Similar Mail", isOn: $state.stacking)
            Toggle("Environment Colours", isOn: $state.environmentColors)
            Divider()
            Toggle("Unread Only", isOn: $state.unreadOnly)
            Toggle("Only Mail with Issues", isOn: $state.issuesOnly)
            if inbox.mailbox.projectOptions != nil { Toggle("Saved Examples Only", isOn: $ui.filters.saved) }
            Divider()
            choices
            Divider()
            if case .project(let name) = state.scope, name != "Unsorted" {
                Button("Project Settings…") { ui.project = ProjectEdit(name: name) }
            }
            Button("Save as Smart Folder") { inbox.saveSearch() }.disabled(!on && state.search.isEmpty)
            Button("Clear Filters") { inbox.clearFilters() }.disabled(!on && state.search.isEmpty)
        } label: {
            Image(systemName: "slider.horizontal.3").font(.system(size: 14)).foregroundStyle(on ? Look.blue : Look.muted).frame(width: 26, height: 26).contentShape(.rect)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().hoverWash(7, on: on)
        .accessibilityLabel("Filter").accessibilityValue(on ? "On" : "").help("Filter")
    }

    @ViewBuilder private var choices: some View {
        @Bindable var ui = inbox.state.inbox
        let scoped = inbox.messages(in: inbox.state.scope), context = inbox.context
        let environments = Set(scoped.map { context.environment($0).name }).union(ui.filters.environment.isEmpty ? [] : [ui.filters.environment]).sorted()
        let tags = Set(scoped.flatMap(\.labels)).union(ui.filters.tags).sorted()
        var seen = Set<InboxFilters.Run>()
        let runs = scoped.filter { $0.hasRun && seen.insert(.test(station: $0.workstation, id: $0.run)).inserted }
        Picker("Environment", selection: $ui.filters.environment) {
            Text("All Environments").tag("")
            ForEach(environments, id: \.self) { Text($0).tag($0) }
        }.pickerStyle(.menu)
        Picker("Workstation", selection: $ui.filters.station) {
            Text("All Workstations").tag("")
            ForEach(inbox.mailbox.stations, id: \.self) { Text($0).tag($0) }
        }.pickerStyle(.menu)
        Picker("Run", selection: $ui.filters.run) {
            Text("All Mail").tag(InboxFilters.Run?.none)
            Text("Ordinary Mail").tag(InboxFilters.Run?.some(.ordinary))
            ForEach(runs) { Text($0.origin).tag(InboxFilters.Run?.some(.test(station: $0.workstation, id: $0.run))) }
        }.pickerStyle(.menu)
        Menu("Tags") {
            ForEach(tags, id: \.self) { tag in
                Toggle(tag, isOn: Binding(get: { ui.filters.tags.contains(tag) }, set: { if $0 { ui.filters.tags.insert(tag) } else { ui.filters.tags.remove(tag) } }))
            }
        }
        .disabled(tags.isEmpty)
    }
}

/// `.sug`: one guess at a time, with its evidence.
private struct SuggestionRow: View {
    @Inbox private var inbox
    let suggestion: ProjectSuggestion
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            MaskedSentence(before: bold("\(suggestion.ids.count) emails from "), value: bold(suggestion.sender), after: AttributedString(" have no project."))
                .font(.system(size: 12)).lineSpacing(1.5).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Button("Assign to \(inbox.mailbox.projectTitle(suggestion.project))…") { inbox.state.pop = inbox.state.pop == .assign ? nil : .assign }
                    .buttonStyle(.mac(primary: true, small: true)).popAnchor(.assign)
                Button("Ignore") { inbox.personal.hiddenSuggestions.insert(suggestion.key) }.buttonStyle(.mac(small: true))
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 9).frame(maxWidth: .infinity, alignment: .leading)
        .background(Look.wash, in: .rect(cornerRadius: 9)).padding(.horizontal, 7).padding(.bottom, 7)
        .transition(.scale(scale: 0.965).combined(with: .opacity))
    }

    private func bold(_ text: String) -> AttributedString {
        var text = AttributedString(text)
        text.font = .system(size: 12, weight: .bold)
        return text
    }
}

// MARK: One stack

private struct StackRows: View {
    @Inbox private var inbox
    @Environment(\.accessibilityReduceMotion) private var reduce
    let stack: MailStack
    let bursts: [DuplicateBurst]
    let open: Bool
    let pick: (String) -> Void
    let toggle: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            MailRow(stack: stack, bursts: bursts, open: open, pick: pick, toggle: toggle)
            if stack.many {
                if open {
                    ForEach(Array(stack.messages.enumerated()), id: \.element.id) { index, message in
                        ChildRow(message: message, index: index, copies: bursts.contains { $0.messages.contains { $0.id == message.id } }, pick: pick)
                            .id(message.id)
                            .transition(.asymmetric(insertion: reduce ? .opacity : .offset(y: -8).combined(with: .opacity).animation(.easeOut(duration: 0.24).delay(Double(index) * 0.028)), removal: .opacity))
                    }
                } else { StackEdges() }
            }
        }
    }
}

/// `.edges`: two cards behind the top one.
private struct StackEdges: View {
    var body: some View {
        ZStack(alignment: .top) { edge(4).offset(y: -1); edge(14).offset(y: 2) }
            .frame(height: 5, alignment: .top).padding(.horizontal, 14).padding(.top, 1).padding(.bottom, -1).accessibilityHidden(true)
    }
    private func edge(_ inset: CGFloat) -> some View {
        UnevenRoundedRectangle(bottomLeadingRadius: 4, bottomTrailingRadius: 4).fill(Look.wash)
            .overlay { Tray().stroke(Look.edge, lineWidth: 1) }.frame(height: 4).padding(.horizontal, inset)
    }

    /// Sides and bottom only. The card in front hides the top.
    private struct Tray: Shape {
        func path(in rect: CGRect) -> Path {
            let box = rect.insetBy(dx: 0.5, dy: 0.5), radius: CGFloat = 3.5
            var path = Path()
            path.move(to: CGPoint(x: box.minX, y: rect.minY))
            path.addArc(tangent1End: CGPoint(x: box.minX, y: box.maxY), tangent2End: CGPoint(x: box.maxX, y: box.maxY), radius: radius)
            path.addArc(tangent1End: CGPoint(x: box.maxX, y: box.maxY), tangent2End: CGPoint(x: box.maxX, y: rect.minY), radius: radius)
            path.addLine(to: CGPoint(x: box.maxX, y: rect.minY))
            return path
        }
    }
}

private struct MailRow: View {
    @Inbox private var inbox
    @State private var hovered = false
    let stack: MailStack
    let bursts: [DuplicateBurst]
    let open: Bool
    let pick: (String) -> Void
    let toggle: () -> Void

    var body: some View {
        let state = inbox.state, message = stack.newest, star = inbox.personal.stars[message.id]
        let selected = !open && stack.messages.contains { state.selected.contains($0.id) }
        let unread = !inbox.mailbox.projectLibrary.readIDs.contains(message.id), code = message.action?.code
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 7) {
                Text(inbox.subject(message)).type(13, .semibold).lineSpacing(1).lineLimit(2).padding(.bottom, 1).frame(maxWidth: .infinity, alignment: .topLeading)
                    .help(state.privacy ? "" : message.title)
                if star != nil { Image(systemName: "star").font(.system(size: 10.5, weight: .medium)).foregroundStyle(Look.star).frame(height: 15).accessibilityLabel("Starred") }
                if stack.many { count }
            }
            meta(message).padding(.top, 1)
            if let note = star?.note, !note.isEmpty { Masked(note).type(11.5).foregroundStyle(Look.muted).lineLimit(1).padding(.top, 2) }
        }
        .padding(.leading, 17).padding(.trailing, 9).padding(.vertical, 8)
        .overlay(alignment: .topLeading) { if unread { Circle().fill(Look.accent).frame(width: 6, height: 6).offset(x: 6, y: 13) } }
        .overlay(alignment: .bottom) { if !selected { Look.edge.frame(height: 1).padding(.leading, 17).padding(.trailing, 9) } }
        .overlay(alignment: .bottomTrailing) {
            if hovered, let code {
                Button(state.copied == message.id ? "Copied" : "Copy Code") { state.copyCode(code, from: message.id) }
                    .buttonStyle(.mac(small: true)).padding(.trailing, 8).padding(.bottom, 5)
            }
        }
        .contentShape(.rect).background(selected ? Look.selection : hovered ? Look.wash : .clear, in: .rect(cornerRadius: 8))
        .onHover { hovered = $0 }
        .onTapGesture { pick(message.id) }
        .draggable(drag) { MailDragPreview(message: message, count: drag.ids.count) }
        .contextMenu { MailMenu(message: message, stack: open ? nil : stack) }
        .accessibilityElement(children: .combine).accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityValue(unread ? "Unread" : "Read").accessibilityAction { pick(message.id) }
        .accessibilityActions {
            if stack.many { Button(open ? "Collapse Stack" : "Expand Stack", action: toggle) }
            if let code { Button("Copy Code") { state.copyCode(code, from: message.id) } }
        }
    }

    /// A closed stack moves as one, unless other rows are selected with it.
    private var drag: MailDrag {
        let own = Set(open ? [stack.newest.id] : stack.messages.map(\.id)), selected = inbox.state.selected
        let joined = selected.count > 1 && !own.isDisjoint(with: selected)
        return MailDrag(source: inbox.commands.dragSource, ids: joined ? selected : own)
    }

    private var count: some View {
        let whole = bursts.first { $0.messages.count == stack.messages.count }
        return Button(action: toggle) {
            HStack(spacing: 3) {
                Text(whole?.label ?? "\(stack.messages.count)")
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .medium)).rotationEffect(.degrees(open ? 90 : 0))
            }
            .font(.system(size: 11, weight: .semibold)).monospacedDigit().foregroundStyle(bursts.isEmpty ? Look.ink : Look.warn)
            .padding(.leading, 7).padding(.trailing, 6).frame(height: 19)
            .background(bursts.isEmpty ? Look.wash2 : Look.amber.opacity(0.15), in: .capsule).contentShape(.capsule)
        }
        .buttonStyle(.plain).fixedSize().help(bursts.isEmpty ? "\(stack.messages.count) similar emails" : "Possible duplicate")
        .accessibilityLabel("\(stack.messages.count) emails" + (bursts.isEmpty ? "" : ", possible duplicate")).accessibilityValue(open ? "Expanded" : "Collapsed")
    }

    private func meta(_ message: Message) -> some View {
        let mailbox = inbox.mailbox, errors = message.issues.count { $0.severity == "error" }, warnings = message.issues.count - errors
        return HStack(spacing: 5) {
            HStack(spacing: 0) {
                if mailbox.savedIDs.contains(message.id) { Image(systemName: "bookmark.fill").font(.system(size: 8.5)).foregroundStyle(Look.blue).padding(.trailing, 4).accessibilityLabel("Saved example") }
                origin(message).lineLimit(1)
            }
            if errors > 0 { issues(errors, "exclamationmark.octagon", Look.red, "error") }
            if warnings > 0 { issues(warnings, "exclamationmark.triangle", Look.warn, "warning") }
            Spacer(minLength: 4)
            Text(InboxActions.when(message.capturedAt)).monospacedDigit().fixedSize().opacity(hovered && message.action?.code != nil ? 0 : 1)
                .help(message.capturedAt.formatted(date: .complete, time: .standard))
        }
        .type(11).foregroundStyle(Look.muted).frame(height: 16)
    }

    /// One text, so the end is what gets cut when the column is narrow.
    private func origin(_ message: Message) -> Text {
        let environment = inbox.data.environment(of: message)
        let run = message.runNumber.map { " · Run \($0)" } ?? (message.hasRun ? " · Run \(message.run.prefix(8))" : "")
        return Text("\(Text(inbox.mailbox.projectTitle(message.project))) \(EnvironmentText.text(environment, inbox)) · \(inbox.mailbox.stationTitle(message.workstation))\(run)")
    }

    private func issues(_ count: Int, _ symbol: String, _ color: Color, _ name: String) -> some View {
        HStack(spacing: 4) { Image(systemName: symbol).font(.system(size: 10)); Text("\(count)") }
            .foregroundStyle(color).fixedSize().accessibilityElement().accessibilityLabel("\(count) \(name)\(count == 1 ? "" : "s")")
    }
}

/// `.kid`: one email inside an open stack, by what makes it different.
private struct ChildRow: View {
    @Inbox private var inbox
    @State private var hovered = false
    let message: Message
    let index: Int
    let copies: Bool
    let pick: (String) -> Void

    var body: some View {
        let selected = inbox.state.selected.contains(message.id)
        HStack(spacing: 7) {
            label.type(12).monospacedDigit().lineLimit(1)
            Spacer(minLength: 4)
            Text(copies ? Self.precise(message.capturedAt) : InboxActions.when(message.capturedAt)).font(.system(size: 11)).monospacedDigit().foregroundStyle(Look.muted).fixedSize()
        }
        .padding(.leading, 32).padding(.trailing, 9).frame(height: 29)
        .overlay(alignment: .leading) { Look.wash2.frame(width: 1).padding(.leading, 20) }
        .contentShape(.rect).background(selected ? Look.selection : hovered ? Look.wash : .clear, in: .rect(cornerRadius: 7))
        .onHover { hovered = $0 }
        .onTapGesture { pick(message.id) }
        .draggable(MailDrag(source: inbox.commands.dragSource, ids: selected ? inbox.state.selected : [message.id])) { MailDragPreview(message: message, count: selected ? inbox.state.selected.count : 1) }
        .contextMenu { MailMenu(message: message, stack: nil) }
        .accessibilityElement(children: .combine).accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton).accessibilityAction { pick(message.id) }
    }

    @ViewBuilder private var label: some View {
        if let code = message.action?.code { Masked(Stacks.spaced(code)) }
        else if copies, let ending = Stacks.ending(message) { Text("\(index + 1). ID ends \(ending)") }
        else { Text(inbox.subject(message)) }
    }

    /// "10:34:19.391", since a burst can fit inside one second.
    private static func precise(_ date: Date) -> String {
        date.formatted(.verbatim("\(hour: .defaultDigits(clock: .twelveHour, hourCycle: .oneBased)):\(minute: .twoDigits):\(second: .twoDigits).\(secondFraction: .fractional(3))", timeZone: .current, calendar: .current))
    }
}

/// Right-click on an email.
private struct MailMenu: View {
    @Inbox private var inbox
    let message: Message
    let stack: MailStack?

    var body: some View {
        let state = inbox.state, mailbox = inbox.mailbox, commands = inbox.commands
        let several = state.selected.count > 1 && state.selected.contains(message.id), ids = several ? state.selected : [message.id]
        let read = mailbox.projectLibrary.readIDs.contains(message.id), saved = mailbox.savedIDs.contains(message.id)
        Button(read ? "Mark as Unread" : "Mark as Read") { inbox.markRead(ids, !read) }
        Button("Star…") { inbox.star(message) }.disabled(several)
        if mailbox.projectOptions != nil { Button(saved ? "Remove from Saved Examples" : "Save as Example") { inbox.saveExample(message, !saved) }.disabled(commands.busy || several) }
        Divider()
        Button("Compare with Previous") { inbox.compare(message) }.disabled(inbox.previous(message) == nil || several)
        Button("Create Test from Email…") { inbox.test(message) }.disabled(several)
        if MacAgents.shared.available(inbox.data) { Button("Fix with an Agent") { MacAgents.shared.begin(message, state) }.disabled(several) }
        Divider()
        Menu("Assign to Project") {
            ForEach(mailbox.sidebarProjects.filter { mailbox.projectRules?[$0] != nil }, id: \.self) { project in
                Button(mailbox.projectTitle(project)) {
                    let all = several ? ids : Set(stack?.messages.map(\.id) ?? [message.id])
                    commands.prepareAssignment(project, ids: all, quick: false, fromMenu: true, mailbox: mailbox)
                }
            }
        }
        .disabled(commands.busy || mailbox.projectRules?.isEmpty != false)
        if mailbox.projectOptions != nil {
            Button(several ? "Move \(ids.count) Emails to Trash" : "Move to Trash", role: .destructive) { inbox.trash(ids) }
            if let stack, stack.many, !several { Button("Move All \(stack.messages.count) to Trash", role: .destructive) { inbox.trash(Set(stack.messages.map(\.id))) } }
        }
    }
}

// MARK: Nothing to show

private struct EmptyInbox: View {
    @Inbox private var inbox
    let showSettings: (SettingsPage) -> Void

    var body: some View {
        let state = inbox.state, mailbox = inbox.mailbox
        Group {
            if mailbox.starting || !mailbox.started || (mailbox.refreshing && mailbox.messages.isEmpty && mailbox.fleet.lastRefresh == nil) {
                Spinner(size: 20).frame(maxWidth: .infinity)
            } else if !state.search.isEmpty {
                empty("magnifyingglass", "No emails match.") { Button("Where’s My Email?") { state.panel = .trace(state.search) }.buttonStyle(.mac) }
            } else if inbox.filtering {
                empty("magnifyingglass", "No emails match.") { Button("Clear Filters") { inbox.clearFilters() }.buttonStyle(.mac) }
            } else if mailbox.messages.isEmpty, mailbox.relay == nil, mailbox.local == nil, mailbox.connectionIssue == nil {
                empty("laptopcomputer.and.iphone", "Sign in with Webbuildr to read mail from your workstations.") { Button("Connect Fleet") { showSettings(.devices) }.buttonStyle(.mac(primary: true)) }
            } else if mailbox.messages.isEmpty, mailbox.connectionIssue != nil {
                empty("wifi.exclamationmark", "Mailcatcher couldn’t refresh your mail.") { Button("Connection Settings") { showSettings(InboxNotices.page(mailbox)) }.buttonStyle(.mac) }
            } else if state.scope == .starred { empty("star", "Star an email to keep it handy here.") }
            else if state.scope == .project("Unsorted") { empty("checkmark", "Every email has a project.") }
            else if mailbox.messages.isEmpty { empty("tray", "No mail yet. New captures will appear here.") }
            else { empty("magnifyingglass", "No emails match.") }
        }
        .padding(.vertical, 60).padding(.horizontal, 20)
    }

    private func empty(_ symbol: String, _ text: String) -> some View { empty(symbol, text) { EmptyView() } }
    private func empty<Action: View>(_ symbol: String, _ text: String, @ViewBuilder action: () -> Action) -> some View {
        VStack(spacing: 0) {
            Image(systemName: symbol).font(.system(size: 21)).frame(height: 26).accessibilityHidden(true)
            Text(text).multilineTextAlignment(.center).padding(.top, 8).padding(.bottom, 12)
            action()
        }
        .foregroundStyle(Look.muted).frame(maxWidth: .infinity)
    }
}
#endif
