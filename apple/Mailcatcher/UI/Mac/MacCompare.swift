#if os(macOS)
import SwiftUI

/// Both emails in a comparison, and what is different.
@MainActor @Observable
final class ComparePair {
    private(set) var before: Message?
    private(set) var after: Message?
    private(set) var changes: [MailChange]?
    private(set) var failure: String?
    /// Saved Examples this email could be compared with instead.
    private(set) var examples: [String] = []

    func load(_ request: CompareRequest, _ mailbox: Mailbox, _ data: MacData) async {
        before = nil; after = nil; changes = nil; failure = nil
        do {
            async let old = Self.open(request.before, mailbox, data)
            async let new = Self.open(request.after, mailbox, data)
            let pair = try await (old, new)
            try Task.checkCancellation()
            (before, after) = pair
            if mailbox.savedIDs.contains(request.before) {
                let ids = (try? await mailbox.projectAction(.list, name: pair.1.project)) ?? []
                examples = ids.filter { $0 != pair.1.id && mailbox.savedIDs.contains($0) }.sorted(by: >)
            }
            guard !request.duplicate else { changes = []; return }
            // A version is asked about through the capture it kept.
            changes = data.supports("changes") ? try await data.changes(pair.1.id, since: request.before).changes : nil
        } catch { if !Task.isCancelled, !(error is CancellationError) { failure = error.localizedDescription } }
    }

    /// Saved Examples can be older than the inbox.
    private static func open(_ source: String, _ mailbox: Mailbox, _ data: MacData) async throws -> Message {
        guard !source.hasPrefix("version:"), !mailbox.messages.contains(where: { $0.id == source }), mailbox.savedIDs.contains(source),
              let client = mailbox.relay ?? mailbox.local else { return try await data.load(source) }
        let example = try await client.message(source)
        guard client == (mailbox.relay ?? mailbox.local), mailbox.savedIDs.contains(source) else { throw ClientError("This example is no longer in the project.") }
        return example.checked(for: mailbox.projectOptions?[example.project])
    }
}

struct MacCompare: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacData.self) private var data
    @Environment(MacState.self) private var state
    @State private var pair = ComparePair()
    @State private var old = CanvasController()
    @State private var new = CanvasController()

    struct Sources: Equatable { let before, after: String }

    var body: some View {
        if let request = state.compare {
            VStack(spacing: 0) {
                WideHeader(title: title(request), size: 16, back: { state.compare = nil }) {
                    Segments(items: CompareRequest.Mode.allCases.map { .init(value: $0, title: $0.rawValue) },
                             selection: Binding { request.mode } set: { state.compare?.mode = $0; state.compare?.focus = nil })
                }
                if let before = pair.before, let after = pair.after {
                    let narrow = state.tight && request.mode == .side
                    PreviewImages(message: before, anchor: before.id, active: remote(request.before)) { left, leftImages in
                        PreviewImages(message: after, anchor: after.id, active: remote(request.after)) { right, rightImages in
                            HStack(spacing: 0) {
                                stage(request, left, right).frame(maxWidth: .infinity, maxHeight: .infinity).background(Look.bar)
                                if !narrow {
                                    CompareSide(request: request, pair: pair, before: before, after: after, images: [leftImages, rightImages].compactMap { $0 })
                                        .frame(width: 250).leadingEdge()
                                }
                            }
                        }
                    }
                } else {
                    VStack(spacing: 10) {
                        if let failure = pair.failure {
                            Text("Can’t compare these emails").type(14, .bold)
                            Text(failure).foregroundStyle(Look.muted).multilineTextAlignment(.center)
                        } else { Spinner() }
                    }
                    .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity).background(Look.bar)
                }
            }
            .task(id: Sources(before: request.before, after: request.after)) { await pair.load(request, mailbox, data) }
            .onChange(of: request.focus) { reveal(request.focus) }
            // Something can open a comparison already pointed at one change.
            .onChange(of: new.drawn) { _, drawn in if drawn == 1 { reveal(request.focus) } }
            .onChange(of: pair.changes) { reveal(request.focus) }
            .onExitCommand { state.compare = nil }
        }
    }

    private func remote(_ source: String) -> Bool { mailbox.messages.contains { $0.id == source } }

    private func title(_ request: CompareRequest) -> String {
        guard state.privacy, request.template == nil else { return request.title }
        return pair.after.map { Privacy.subject($0, hidden: true, template: nil, projects: [mailbox.projectTitle($0.project)]) } ?? "Comparison"
    }

    /// Changes this person can see: not ignored, in a kind they chose, and
    /// somewhere on the page.
    private func shown(_ request: CompareRequest) -> [MailChange] {
        CompareSide.visible(pair.changes ?? [], ignored: data.ignored(in: request.template), kinds: request.kinds)
    }

    private func reveal(_ id: String?) {
        guard let id, let change = pair.changes?.first(where: { $0.id == id }) else { return }
        if let path = change.path, !path.isEmpty { new.reveal(path) } else if let path = change.beforePath, !path.isEmpty { old.reveal(path) }
    }

    // MARK: Stage

    private func stage(_ request: CompareRequest, _ before: Message, _ after: Message) -> some View {
        let narrow = state.tight && request.mode == .side, room = max(200, state.mainWidth - (narrow ? 0 : 250) - 44), side = request.mode == .side
        // Wide enough for either email, so a comparison never cuts one off.
        let width = max(600, min(1200, max(old.needs ?? 0, new.needs ?? 0, wide))), scale = min(1, room / (side ? width * 2 + 16 : width))
        let changes = shown(request), focused = changes.filter { $0.id == request.focus }
        let marked = request.focus != nil ? focused : request.mode == .slider ? [] : changes
        let labels = !side && !state.privacy
        let ahead = MailChange.marks(marked, place: .beside).map { mark in var mark = mark; if !labels { mark.label = "" }; return mark }
        let behind = MailChange.marks(marked.filter { ($0.path ?? "").isEmpty }, place: .beside, before: true).map { mark in var mark = mark; if !labels { mark.label = "" }; return mark }
        return ScrollView {
            VStack(spacing: 0) {
                HStack(alignment: .firstTextBaseline) {
                    if pair.examples.count > 1, mailbox.savedIDs.contains(request.before) {
                        InboxSelect(title: "Saved Example", options: pair.examples.map { id in .init(id, "Saved Example, " + day(id)) },
                                    selection: Binding { request.before } set: { state.compare?.before = $0; state.compare?.focus = nil }, fill: false)
                    } else { Text(name(before, request.before, request, first: true)) }
                    Spacer()
                    Text(name(after, request.after, request, first: false))
                }
                .type(11.5, .bold).foregroundStyle(Look.muted).lineLimit(1).frame(minHeight: 15.5).padding(.horizontal, 22).padding(.top, 9).padding(.bottom, 7)
                Group {
                    if side {
                        HStack(alignment: .top, spacing: 14) {
                            sheet(before, old, behind, width, scale)
                            sheet(after, new, ahead, width, scale)
                        }
                    } else { layered(request, before, after, ahead, behind, width, scale) }
                }
                .padding(.horizontal, 22).padding(.bottom, 26)
            }
            .frame(minWidth: 0, maxWidth: .infinity)
        }
        .onChange(of: new.needs) { _, needs in wide = max(wide, needs ?? 0) }
        .onChange(of: old.needs) { _, needs in wide = max(wide, needs ?? 0) }
        .onChange(of: Sources(before: request.before, after: request.after)) { wide = 0 }
    }
    @State private var wide: CGFloat = 0

    private func canvas(_ message: Message, _ controller: CanvasController, _ marks: [MailMark], _ width: CGFloat, _ scale: CGFloat, passive: Bool = false) -> some View {
        MailCanvas(html: message.page, styles: message.styles, style: CanvasStyle(privacy: state.privacy, marks: marks), controller: controller, layout: width, scrolls: false, passive: passive)
            .frame(width: width * scale, height: max(1, controller.height * scale))
    }

    private func sheet(_ message: Message, _ controller: CanvasController, _ marks: [MailMark], _ width: CGFloat, _ scale: CGFloat) -> some View {
        canvas(message, controller, marks, width, scale).modifier(Paper())
    }

    /// The old email over the new one, up to the divider.
    private func layered(_ request: CompareRequest, _ before: Message, _ after: Message, _ ahead: [MailMark], _ behind: [MailMark], _ width: CGFloat, _ scale: CGFloat) -> some View {
        let slider = request.mode == .slider
        let size = CGSize(width: width * scale, height: max(1, (slider ? max(new.height, old.height) : new.height) * scale))
        return ZStack(alignment: .topLeading) {
            canvas(after, new, ahead, width, scale)
            if slider {
                VStack(spacing: 0) { canvas(before, old, behind, width, scale, passive: true); Spacer(minLength: 0) }
                    .frame(width: size.width, height: size.height).background(Look.base)
                    .mask(alignment: .leading) { Rectangle().frame(width: size.width * request.split) }
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .modifier(Paper())
        .overlay(alignment: .topLeading) {
            if slider {
                SplitDivider(split: Binding { request.split } set: { state.compare?.split = $0 }, label: "Divider between the two versions", size: size, space: "comparison", scale: scale)
            }
        }
        .coordinateSpace(.named("comparison"))
    }

    // MARK: Names

    private func day(_ id: String) -> String { mailbox.messages.first { $0.id == id }.map { ReaderTime.short($0.capturedAt) } ?? "ID ends \(id.suffix(4))" }

    private func name(_ message: Message, _ source: String, _ request: CompareRequest, first: Bool) -> String {
        if request.duplicate { return ReaderTime.exact(message.capturedAt) }
        let day = ReaderTime.day(message.capturedAt)
        if source.hasPrefix("version:"), let number = source.split(separator: ":").last { return "Version \(number), \(day)" }
        if let variant = message.labels.first(where: { $0 == "variant-a" || $0 == "variant-b" }), request.title == message.experiment { return "Variant \(variant.suffix(1).uppercased()), \(InspectorDetails.size(message.size))" }
        if first, mailbox.savedIDs.contains(source) { return "Saved Example, \(day)" }
        if let template = data.template(for: message), !template.suggested, let number = data.version(of: message, in: template) { return "Version \(number), \(day)" }
        return "\(first ? "Earlier email" : "This email"), \(day)"
    }
}

/// `.frame` without a phone's corners.
private struct Paper: ViewModifier {
    func body(content: Content) -> some View {
        content.background(Look.base).clipShape(.rect(cornerRadius: 6))
            .background { RoundedRectangle(cornerRadius: 6).fill(Look.base).shadow(color: .black.opacity(0.1), radius: 9, y: 5) }
            .overlay { RoundedRectangle(cornerRadius: 6).stroke(Look.edge, lineWidth: 1).allowsHitTesting(false) }
    }
}

/// The list on the right: kinds with counts, changes that jump, and checks.
struct CompareSide: View {
    @Environment(MacData.self) private var data
    @Environment(MacState.self) private var state
    let request: CompareRequest
    let pair: ComparePair
    let before: Message
    let after: Message
    let images: [ImageOptions]
    @State private var checking = false
    @State private var expected = ""
    @State private var checked = false

    static let kinds = [("content", "Content"), ("colour", "Colour"), ("images", "Images"), ("spacing", "Spacing")]

    static func visible(_ changes: [MailChange], ignored: Set<String>, kinds: Set<String>) -> [MailChange] {
        changes.filter { change in
            !ignored.contains(change.id) && !((change.path ?? "").isEmpty && (change.beforePath ?? "").isEmpty) && change.kinds.contains { kinds.contains($0) }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if request.duplicate { duplicate } else { differences }
                ForEach(Array(images.enumerated()), id: \.offset) { _, options in
                    options.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).type(12.5).foregroundStyle(Look.muted).padding(.top, 12)
                }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { expected = before.quoted ?? after.quoted ?? ""; checking = request.title == after.experiment && !after.experiment.isEmpty }
    }

    @ViewBuilder private var duplicate: some View {
        let same = before.digest == after.digest
        Text(same ? "Content matches" : "Content differs").bold()
        Text(same ? "Only the Message-ID and time differ." : "The subject, text, links or files aren’t the same.").foregroundStyle(Look.muted).padding(.top, 5).padding(.bottom, 12)
        Facts(rows: [.init(name: "First ID ends", value: Stacks.ending(before) ?? "None", mono: true), .init(name: "Second", value: Stacks.ending(after) ?? "None", mono: true)])
    }

    @ViewBuilder private var differences: some View {
        let ignored = data.ignored(in: request.template), every = pair.changes ?? [], seen = every.filter { !ignored.contains($0.id) }
        let shown = Self.visible(every, ignored: ignored, kinds: request.kinds), hidden = every.filter { ignored.contains($0.id) }
        if pair.changes == nil {
            // An older service can't explain the differences, only find them.
            let changed = Comparison(a: before, b: after).changes
            Text(pair.failure ?? (changed.isEmpty ? "Subject, content and links match." : "Changed: \(changed.joined(separator: ", ")).")).foregroundStyle(Look.muted).padding(6)
        } else {
            LazyVGrid(columns: [GridItem(spacing: 6), GridItem()], spacing: 6) {
                ForEach(Self.kinds, id: \.0) { kind, name in
                    KindPill(name: name, count: seen.filter { $0.kinds.contains(kind) }.count, on: request.kinds.contains(kind)) {
                        state.compare?.kinds.formSymmetricDifference([kind])
                        state.compare?.focus = nil
                    }
                }
            }
            .padding(.bottom, 11)
            ForEach(shown) { change in
                ChangeRow(change: change, on: request.focus == change.id) {
                    state.compare?.focus = request.focus == change.id ? nil : change.id
                }
            }
            if shown.isEmpty { Text(seen.isEmpty ? "No visible changes between these versions." : "Nothing in the kinds you chose.").foregroundStyle(Look.muted).padding(6) }
            if !hidden.isEmpty {
                Text("Ignored: \(hidden.map { (state.privacy ? $0.hiddenName : $0.name).lowercased() }.joined(separator: ", ")).").type(11.5).foregroundStyle(Look.muted)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 5).padding(.top, 12)
            }
        }
        Disclosure(title: "Check both", open: $checking) { checks }.padding(.horizontal, 5).padding(.top, 14)
    }

    private var checks: some View {
        VStack(alignment: .leading, spacing: 8) {
            Group {
                // Filled in from the email, so Privacy Mode shows dots.
                if state.privacy { SecureField("Expected text", text: $expected) } else {
                    TextField("Expected text", text: $expected, prompt: Text("Expected text (optional)").foregroundStyle(Look.hint))
                }
            }
            .labelsHidden().macField()
                .onChange(of: expected) { checked = false }.onSubmit { checked = true }
            Button("Check Both") { checked = true }.buttonStyle(.mac(primary: true, fill: true))
            if checked { result(before, "Left"); result(after, "Right") }
        }
        .padding(.top, 8)
    }

    private func result(_ message: Message, _ side: String) -> some View {
        let checks = Comparison(a: before, b: after).checks(for: message, reference: expected)
        return VStack(alignment: .leading, spacing: 3) {
            Text("\(side): \(checks.filter(\.passed).count) of \(checks.count) passed").type(12, .semibold)
            ForEach(checks) { check in
                HStack(spacing: 6) {
                    Image(systemName: check.passed ? "checkmark" : "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(check.passed ? Look.green : Look.red).frame(width: 12)
                    if state.privacy, check.label.hasPrefix("Contains") { Text("Contains the expected text") } else { Text(check.label) }
                }
                .type(12).accessibilityElement(children: .combine).accessibilityValue(check.passed ? "Passed" : "Failed")
            }
        }
    }
}

private struct KindPill: View {
    let name: String
    let count: Int
    let on: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let color = Look.dynamic(0x0062D1, 0x0062D1)
        Button(action: action) {
            HStack(spacing: 4) {
                if on { Image(systemName: "checkmark").font(.system(size: 9.5, weight: .medium)).frame(width: 12) }
                Text(name).frame(maxWidth: .infinity, alignment: .leading)
                Text("\(count)").monospacedDigit()
            }
            .type(11, .semibold).foregroundStyle(on ? Look.tinted(color, dark: scheme == .dark) : Look.muted).padding(.horizontal, 7).frame(height: 23)
            .background((on ? color : Look.dynamic(0x777780, 0x777780)).opacity(0.13), in: .rect(cornerRadius: 5)).contentShape(.rect)
        }
        .buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : []).accessibilityLabel("\(name), \(count)")
    }
}
#endif
