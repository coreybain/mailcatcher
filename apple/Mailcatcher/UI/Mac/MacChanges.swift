#if os(macOS)
import SwiftUI

/// Something an email can be compared with.
struct Baseline: Equatable, Identifiable {
    /// A message ID or `version:TEMPLATE_ID:N`, like `CompareRequest`.
    let source: String
    let label: String
    var id: String { source }
}

extension MacData {
    /// Which version of its template this email is. A version keeps only one
    /// of its captures, so the others are matched by design, then by date.
    func version(of message: Message, in template: MailTemplate) -> Int? {
        if let own = template.versions.first(where: { $0.messageId == message.id }) { return own.number }
        if let layout = message.layout, !layout.isEmpty {
            if let same = template.versions.first(where: { $0.layout == layout }) { return same.number }
        }
        let then = template.versions.filter { $0.firstSeen.addingTimeInterval(-1) <= message.capturedAt && message.capturedAt <= $0.lastSeen.addingTimeInterval(1) }
        if then.count == 1 { return then[0].number }
        guard let newest = template.history.first, message.capturedAt >= newest.firstSeen else { return nil }
        return newest.number
    }

    /// The last three versions before this one, and any Saved Example of the
    /// same template. Newest first.
    func baselines(for message: Message) -> [Baseline] {
        guard let mailbox, let template = template(for: message), !template.suggested else { return [] }
        let own = version(of: message, in: template)
        let examples = mailbox.messages.filter { $0.id != message.id && mailbox.savedIDs.contains($0.id) && self.template(for: $0)?.id == template.id }
        return Self.baselines(template, own: own, examples: examples.map { (id: $0.id, version: version(of: $0, in: template), captured: $0.capturedAt) })
    }

    static func baselines(_ template: MailTemplate, own: Int?, examples: [(id: String, version: Int?, captured: Date)]) -> [Baseline] {
        let saved = Set(examples.compactMap(\.version))
        let earlier = own.map { own in template.history.filter { $0.number < own }.prefix(3) } ?? []
        return earlier.filter { !saved.contains($0.number) }.map { Baseline(source: source(template, $0.number), label: "Version \($0.number), \(ReaderTime.day($0.lastSeen))") }
            + examples.prefix(5).map { Baseline(source: $0.id, label: "Saved Example, " + ($0.version.map { "version \($0)" } ?? ReaderTime.day($0.captured))) }
    }
}

/// What changed in the open email since its baseline.
@MainActor @Observable
final class ChangeHistory {
    struct Request: Equatable { let id: String?; let since: String? }
    private(set) var template: MailTemplate?
    private(set) var baselines: [Baseline] = []
    private(set) var since: String?
    private(set) var failure: String?
    private(set) var loading = false
    private var changes: [MailChange] = []

    /// Someone's own choice when it still applies, or the version before.
    static func chosen(_ options: [Baseline], _ choice: String?) -> String? {
        options.first { $0.source == choice }?.source ?? options.first?.source
    }

    func request(_ message: Message?, version: Int?, _ state: MacState, _ data: MacData) -> Request {
        guard let message, version == nil, data.supports("changes") else { return Request(id: nil, since: nil) }
        let choice = data.template(for: message).flatMap { state.baselines[$0.id] }
        return Request(id: message.id, since: Self.chosen(data.baselines(for: message), choice))
    }

    func load(_ message: Message?, version: Int?, _ state: MacState, _ data: MacData) async {
        let request = request(message, version: version, state, data)
        template = message.flatMap { data.template(for: $0) }
        baselines = request.id == nil ? [] : message.map { data.baselines(for: $0) } ?? []
        failure = nil
        if since != request.since || request.since == nil { changes = [] }
        since = request.since
        guard let id = request.id, let source = request.since else { return }
        loading = true
        defer { loading = false }
        do {
            let list = try await data.changes(id, since: source)
            try Task.checkCancellation()
            changes = list.changes
        } catch { if !Task.isCancelled { changes = []; failure = error.localizedDescription } }
    }

    func live(_ state: MacState, _ data: MacData) -> [MailChange] {
        let ignored = data.ignored(in: template?.id)
        return changes.filter { !ignored.contains($0.id) }
    }
    func ignored(_ data: MacData) -> [MailChange] {
        let ignored = data.ignored(in: template?.id)
        return changes.filter { ignored.contains($0.id) }
    }
}

extension MailChange {
    var symbol: String { op == "removed" ? "minus" : op == "added" ? "plus" : "~" }
    /// Size changes with everything else, so it never asks for attention.
    var code: UInt32 { kinds.isEmpty && op == "changed" ? 0x64646B : op == "removed" ? 0xC4271D : op == "added" ? 0x1B7A37 : 0xB06A00 }
    /// Says what kind of thing changed without any words from the email.
    var hiddenTitle: String { "\(hiddenName) \(op == "changed" ? "changed" : op)" }
    /// An attachment's name is its file name, which can name a person.
    var hiddenName: String { id.hasPrefix("attachment:") ? "Attachment" : name }

    /// Outlines for a list of changes. One element gets one label.
    static func marks(_ changes: [MailChange], place: MailMark.Place = .above, before: Bool = false) -> [MailMark] {
        var marks = [MailMark]()
        for change in changes {
            guard let path = before ? change.beforePath : change.path, !path.isEmpty else { continue }
            let label = change.label ?? ""
            if let at = marks.firstIndex(where: { $0.path == path }) {
                if !label.isEmpty { marks[at].label += marks[at].label.isEmpty ? label : ", " + label.prefix(1).lowercased() + label.dropFirst() }
            } else { marks.append(MailMark(path: path, label: label, color: change.code, place: place)) }
        }
        return marks
    }
}

/// `.chg`: one change in plain words.
struct ChangeRow: View {
    @Environment(MacState.self) private var state
    let change: MailChange
    let on: Bool
    var ignore: (() -> Void)?
    let select: () -> Void
    @State private var hovered = false
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: select) {
            HStack(alignment: .top, spacing: 9) {
                Group {
                    if change.symbol == "~" { Text("~").font(.system(size: 12, weight: .bold)) } else { Image(systemName: change.symbol).font(.system(size: 9, weight: .heavy)) }
                }
                .foregroundStyle(.white).frame(width: 16, height: 16)
                .background(Color(nsColor: NSColor(hex: change.code, alpha: 1)), in: .rect(cornerRadius: 5)).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    if state.privacy { Text(change.hiddenTitle) } else {
                        title.accessibilityLabel(spoken)
                        if on, let detail = change.detail, !detail.isEmpty { Text(detail).type(11.5).foregroundStyle(Look.muted) }
                    }
                }
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, minHeight: 16, alignment: .leading)
            }
            .type(12.5).multilineTextAlignment(.leading).padding(.horizontal, 6).padding(.vertical, 7).contentShape(.rect)
        }
        .buttonStyle(.plain).focused($focused).hoverWash(7, on: on).accessibilityAddTraits(on ? .isSelected : [])
        .overlay(alignment: .topTrailing) {
            if let ignore, hovered || focused {
                Button("Ignore", action: ignore).buttonStyle(.mac(small: true)).padding(5).accessibilityLabel("Ignore \(change.name)")
            }
        }
        .onHover { hovered = $0 }
        .contextMenu { if let ignore { Button("Ignore in This Template", action: ignore) } }
        .accessibilityAction(named: "Ignore") { ignore?() }
    }

    private var title: Text {
        var text = Text(change.title)
        // Some titles already say the new value, such as where a button goes.
        if let after = change.after, change.title.contains(after) { return text }
        if let before = change.before, !before.isEmpty { text = text + Text(" ") + Text(before).strikethrough().foregroundStyle(Look.muted) }
        if let after = change.after, !after.isEmpty { text = text + Text(" ") + Text(after) }
        return text
    }
    private var spoken: String {
        change.title + (change.after.map { change.title.contains($0) ? "" : " \($0)" } ?? "") + (change.before.map { ", was \($0)" } ?? "")
    }
}

/// The Changes tab.
struct InspectorChanges: View {
    @Environment(MacData.self) private var data
    @Environment(MacState.self) private var state
    let message: Message
    let version: Int?
    let history: ChangeHistory
    @State private var open = false

    var body: some View {
        if version != nil { empty("This is an earlier version. Compare versions from its template.") }
        else if !data.supports("changes") { empty("Update the \(data.mailbox?.relay == nil ? "listener" : "relay") to see what changed.") }
        else if history.baselines.isEmpty { empty("No earlier version of this template to compare.") }
        else { list }
    }

    private func empty(_ text: String) -> some View {
        Text(text).foregroundStyle(Look.muted).multilineTextAlignment(.center).padding(.horizontal, 12).padding(.vertical, 36).frame(maxWidth: .infinity)
    }

    @ViewBuilder private var list: some View {
        let live = history.live(state, data), ignored = history.ignored(data)
        HStack(spacing: 7) {
            Text("Since").foregroundStyle(Look.muted)
            InboxSelect(title: "Compare with", options: history.baselines.map { .init($0.source, $0.label) },
                        selection: Binding { history.since ?? "" } set: { if let id = history.template?.id { state.baselines[id] = $0 }; state.change = nil; state.marks = [] })
        }
        .padding(.bottom, 9)
        if let failure = history.failure {
            Text(failure).foregroundStyle(Look.muted).padding(6)
        } else if live.isEmpty {
            if history.loading { HStack { Spinner(); Text("Comparing").foregroundStyle(Look.muted) }.padding(6) }
            else { Text("No changes you haven’t ignored.").foregroundStyle(Look.muted).padding(6) }
        }
        ForEach(live) { change in
            ChangeRow(change: change, on: state.change == change.id, ignore: { set(change, ignored: true) }) { select(change) }
        }
        if !ignored.isEmpty {
            Disclosure(title: "\(ignored.count) ignored in this template", open: $open) {
                ForEach(ignored) { change in
                    HStack {
                        Text(state.privacy ? change.hiddenName : change.name).foregroundStyle(Look.muted).frame(maxWidth: .infinity, alignment: .leading)
                        Button("Show Again") { set(change, ignored: false) }.buttonStyle(.macLink(11.5)).accessibilityLabel("Show \(change.name) again")
                    }
                    .type(11.5).padding(.leading, 20).padding(.trailing, 6).padding(.vertical, 3)
                }
            }
            .padding(.horizontal, 5).padding(.top, 11).padding(.bottom, 4)
        }
        Button { compare() } label: { Label("Compare Side by Side", systemImage: "circle.lefthalf.filled") }
            .buttonStyle(.mac(fill: true)).padding(.top, 9)
    }

    private func select(_ change: MailChange) {
        let on = state.change != change.id
        state.format = .preview
        state.view.inbox = false
        state.change = on ? change.id : nil
        state.marks = on ? MailChange.marks([change]) : []
        if on, let path = change.path, !path.isEmpty { state.canvas.reveal(path) }
    }

    /// Shared by everyone on the relay, for this template only.
    private func set(_ change: MailChange, ignored: Bool) {
        guard let template = history.template?.id else { return }
        if ignored { state.change = nil; state.marks = [] }
        Task {
            do { try await data.setIgnored(change.id, ignored, in: template) } catch { state.say(error.localizedDescription) }
        }
    }

    private func compare() {
        guard let since = history.since else { return }
        state.compare = CompareRequest(before: since, after: message.id, title: history.template?.name ?? message.title, template: history.template?.id)
    }
}
#endif
