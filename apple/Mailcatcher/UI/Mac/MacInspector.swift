#if os(macOS)
import SwiftUI

/// Checks, Changes, Details and Ask, beside the open email.
struct MacInspector: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacData.self) private var data
    @Environment(MacState.self) private var state
    @State private var mail = OpenMail()
    @State private var history = ChangeHistory()

    var body: some View {
        let open = mail.message(state.selection, mailbox), count = history.live(state, data).count
        VStack(spacing: 0) {
            Segments(items: MacPane.allCases.map { .init(value: $0, title: $0.rawValue, badge: $0 == .changes && count > 0 ? String(count) : "") },
                     selection: Binding { state.inspector ?? .checks } set: { state.inspect($0) }, fill: true)
                .padding(.horizontal, 12).padding(.top, 11).padding(.bottom, 9).bottomEdge()
            if let open {
                if state.inspector == .ask { MacAsk(message: open.message).frame(maxWidth: .infinity, maxHeight: .infinity) } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            switch state.inspector {
                            case .changes: InspectorChanges(message: open.message, version: version, history: history)
                            case .details: InspectorDetails(message: open.message, complete: open.complete)
                            default: InspectorChecks(message: open.message)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 13).padding(.top, 12).padding(.bottom, 20)
                    }
                    .id(state.inspector)
                }
            } else { Spacer() }
        }
        .task(id: mail.request(state.selection, mailbox)) { await mail.load(state.selection, data) }
        .task(id: history.request(open?.message, version: version, state, data)) { await history.load(open?.message, version: version, state, data) }
        .accessibilityElement(children: .contain).accessibilityLabel("Inspector")
    }

    private var version: Int? {
        guard let source = state.selection, OpenMail.isVersion(source) else { return nil }
        return source.split(separator: ":").last.flatMap { Int($0) }
    }
}

// MARK: Checks

/// Where a finding belongs in the list.
enum FindingGroup: String, CaseIterable {
    case sensitive = "Sensitive information", access = "Accessibility", email = "Email", passed = "Passed", unchecked = "Not checked"

    init(_ finding: Finding) {
        self = finding.severity == "passed" ? .passed : finding.rule.hasPrefix("privacy.") ? .sensitive
            : finding.rule.hasPrefix("a11y.") ? .access : finding.severity == "unchecked" ? .unchecked : .email
    }
}

extension Finding {
    var key: String { [rule, location, path ?? "", message].joined(separator: "\n") }

    /// The words from the mock-up for what older rules already said.
    var title: String {
        if severity == "passed" {
            switch rule {
            case "header.from": return "Sender address is readable"
            case "header.message_id": return "Message-ID is present"
            case "image.missing_alt": return "Images have alt text"
            case "header.date": return "Date is readable"
            case "mime.no_plain_text": return "Has a plain-text alternative"
            case "image.missing_cid": return "Embedded images are included"
            case "template.unexpanded": return "No unfilled template fields"
            default: break
            }
        }
        return message.hasSuffix(".") && !message.dropLast().contains(". ") ? String(message.dropLast()) : message
    }

    var symbol: String {
        switch rule {
        case "a11y.contrast" where severity == "unchecked": "link"
        case "a11y.contrast": "accessibility"
        case "a11y.small_text": "textformat.size"
        case "a11y.link_text": "link"
        case "privacy.api_key", "privacy.password": "key"
        case "privacy.card", "privacy.personal": "info.circle"
        default: severity == "error" ? "exclamationmark.octagon" : severity == "unchecked" ? "questionmark.circle" : "exclamationmark.triangle"
        }
    }

    /// Has a colour to try in the preview.
    var fixable: Bool { rule == "a11y.contrast" && severity == "warning" && path != nil }

    var tint: Color { severity == "error" ? Look.red : severity == "warning" ? Look.warn : severity == "passed" ? Look.green : Look.muted }

    /// What to outline when someone picks this finding.
    var marks: [MailMark] {
        places.map { path in
            var mark = MailMark(path: path, color: severity == "error" ? 0xC4271D : severity == "unchecked" ? 0x64646B : 0xB06A00)
            switch rule {
            case _ where severity == "unchecked": mark.label = "Not checked"; mark.safe = true
            case "a11y.contrast": mark.contrast = true
            case "a11y.small_text": mark.label = detail?["size"].map { "\($0) px" } ?? "Small text"; mark.safe = true
            case "privacy.api_key": mark.label = "API key"; mark.safe = true
            case "privacy.password": mark.label = "Password"; mark.safe = true
            case "privacy.card": mark.label = "Card number"; mark.safe = true
            case "privacy.personal": mark.label = "Personal details"; mark.safe = true
            default: mark.label = detail?["host"] ?? ""
            }
            return mark
        }
    }
}

struct InspectorChecks: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacState.self) private var state
    @Environment(MacPersonal.self) private var personal
    let message: Message
    @State private var unchecked = false

    var body: some View {
        let groups = Dictionary(grouping: message.findings ?? [], by: FindingGroup.init)
        let burst = Stacks.burst(around: message, in: mailbox.messages, separate: personal.separate)
        let listed = [FindingGroup.sensitive, .access, .email].filter { groups[$0]?.isEmpty == false }
        MacFixChecks(message: message)
        if let burst { DuplicateBox(burst: burst) }
        ForEach(Array(listed.enumerated()), id: \.element) { index, group in
            let findings = groups[group] ?? []
            InspectorHeading("\(group.rawValue) (\(findings.count))", first: index == 0 && burst == nil)
            ForEach(findings, id: \.key) { FindingRow(finding: $0, message: message) }
        }
        if let passed = groups[.passed], !passed.isEmpty {
            InspectorHeading("Passed (\(passed.count))", first: listed.isEmpty && burst == nil)
            ForEach(passed, id: \.key) { finding in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "checkmark").font(.system(size: 11.5)).foregroundStyle(Look.green).frame(width: 15, height: 16.5)
                    Text(finding.title).type(12.5).frame(maxWidth: .infinity, minHeight: 16.5, alignment: .leading)
                }
                .padding(.horizontal, 5).padding(.vertical, 6).help(finding.rule).accessibilityElement(children: .combine)
            }
        }
        if message.findings?.isEmpty != false { Text("This email hasn’t been checked.").foregroundStyle(Look.muted) }
        // Things a local capture can't tell. Kept, but out of the way.
        if let rest = groups[.unchecked], !rest.isEmpty {
            Disclosure(title: "\(rest.count) not checked", open: $unchecked) {
                ForEach(rest, id: \.key) { finding in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(finding.title)
                        if !finding.fix.isEmpty { Text(finding.fix).foregroundStyle(Look.muted) }
                    }
                    .type(11.5).fixedSize(horizontal: false, vertical: true).padding(.leading, 15).padding(.top, 6).help(finding.rule)
                }
            }
            .padding(.horizontal, 5).padding(.top, 11)
        }
    }
}

/// `.fd` and the card under it.
private struct FindingRow: View {
    @Environment(MacState.self) private var state
    let finding: Finding
    let message: Message

    var body: some View {
        let on = state.finding == finding.key, fixed = on && state.previewFix && finding.fixable
        VStack(alignment: .leading, spacing: 0) {
            Button(action: select) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: finding.symbol).font(.system(size: 13)).foregroundStyle(fixed ? Look.green : finding.tint).frame(width: 15, height: 16.5)
                    Text(fixed ? finding.title.replacingOccurrences(of: "is hard to read", with: "is easy to read") : finding.title)
                        .type(12.5).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 16.5, alignment: .leading)
                    Image(systemName: on ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .medium)).foregroundStyle(Look.muted).frame(width: 11, height: 16.5)
                }
                .padding(.horizontal, 5).padding(.vertical, 6).contentShape(.rect)
            }
            .buttonStyle(.plain).hoverWash(7, on: on).help("\(finding.rule), \(finding.location)")
            .accessibilityValue(on ? "Expanded" : "Collapsed")
            .contextMenu { Button("Copy Rule Name") { copy(finding.rule) } }
            if on { InspectorCard { card } }
        }
        .calm(.easeOut(duration: 0.2), value: on)
    }

    private func select() {
        let on = state.finding != finding.key
        state.format = .preview
        state.view.inbox = false
        state.finding = on ? finding.key : nil
        // A trial fix belongs to the card that is open.
        state.previewFix = false
        state.marks = on ? finding.marks : []
        if on, let path = finding.places.first { state.canvas.reveal(path) }
    }

    @ViewBuilder private var card: some View {
        switch finding.rule {
        case "a11y.contrast" where finding.fixable: ContrastCard(finding: finding)
        case "privacy.api_key":
            let parts = Self.sentences(finding.fix)
            if let prefix = finding.detail?["prefix"] {
                MaskedSentence(before: "Starts with ", value: mono(prefix), after: AttributedString(". " + (parts.first ?? "")))
            } else { Text(parts.first ?? "") }
            if parts.count > 1 { suggestion(parts.dropFirst().joined(separator: " ")) }
            Button(state.privacy ? "Turn Off Privacy Mode" : "Turn On Privacy Mode") { state.privacy.toggle() }.buttonStyle(.mac(small: true))
        case "link.staging":
            let links = Int(finding.detail?["links"] ?? "") ?? 1
            Text(state.privacy ? "In \(links) \(links == 1 ? "link" : "links")." : "\(finding.detail?["host"] ?? "It") appears in \(links) \(links == 1 ? "link" : "links").")
        case "link.localhost": Text("Use Open Link to choose the \(stationName) preview address.")
        case "mime.no_plain_text":
            Text(finding.fix.isEmpty ? "Text-only mail apps will show nothing." : "Text-only mail apps will show nothing. " + finding.fix)
            if !draft.isEmpty {
                Text("A draft made from this email adds about \((Double(draft.utf8.count) / 1000).formatted(.number.precision(.fractionLength(1)))) KB.").foregroundStyle(Look.muted)
                Button("Copy Draft Text") { copy(draft); state.say("Draft text copied") }.buttonStyle(.mac(small: true))
            }
        // Names the address someone expects mail from.
        case "project.sender" where state.privacy: Masked(finding.fix)
        default:
            Text(finding.fix.isEmpty ? finding.message : finding.fix)
            if let count = finding.detail?["count"] { Text("In \(count) places.").foregroundStyle(Look.muted) }
        }
    }

    private func suggestion(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 0) { Text("Suggested fix").bold(); Text(text) }
    }

    private var stationName: String { mailbox.stationTitle(message.workstation) }
    @Environment(Mailbox.self) private var mailbox
    private var draft: String { message.plainContent.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "\n") }

    private func mono(_ text: String) -> AttributedString {
        var value = AttributedString(text)
        value.font = .system(size: 12, weight: .bold, design: .monospaced)
        return value
    }

    static func sentences(_ text: String) -> [String] {
        text.components(separatedBy: ". ").enumerated().map { index, part in part.hasSuffix(".") ? part : part + "." }.filter { $0 != "." }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// Measured from what is on screen, so it follows dark mode.
private struct ContrastCard: View {
    @Environment(MacState.self) private var state
    let finding: Finding
    @State private var reading: ContrastReading?

    var body: some View {
        @Bindable var state = state
        VStack(alignment: .leading, spacing: 5) {
            if let reading, reading.known {
                let dark = state.view.on && state.view.look == .dark
                let better = dark ? reading.suggested : finding.detail?["suggested"] ?? reading.suggested
                swatch(reading.color, reading.background, reading.ratio, state.previewFix ? Look.muted : Look.warn, "now, needs \(Contrast.need(reading.need))")
                swatch(better, reading.background, Contrast.ratio(better, reading.background) ?? 0, Look.green, "with \(better.uppercased())" + (dark ? ", in dark mode" : ""))
            } else if reading != nil { Text("The background is an image, so contrast can’t be measured.") } else { Text(finding.fix) }
            Toggle(isOn: $state.previewFix) { Text("Preview Fix").frame(maxWidth: .infinity, alignment: .leading) }
                .toggleStyle(InboxSwitch()).padding(.top, 3)
        }
        .task(id: "\(finding.key)\n\(state.canvas.drawn)") {
            guard let path = finding.places.first, let next = await state.canvas.original(path) else { return }
            reading = next
        }
    }

    private func swatch(_ color: String, _ background: String, _ ratio: Double, _ tint: Color, _ note: String) -> some View {
        HStack(spacing: 7) {
            Text("Aa").font(.custom("Helvetica Neue", size: 11).bold()).foregroundStyle(Look.hex(color) ?? Look.ink).frame(width: 30, height: 20)
                .background(Look.hex(background) ?? Look.base, in: .rect(cornerRadius: 5))
                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(Look.edge, lineWidth: 1) }.accessibilityHidden(true)
            Text(Contrast.label(ratio)).bold().foregroundStyle(tint)
            Text(note).foregroundStyle(Look.muted)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: Duplicates

/// When each copy came and which it was. Never says why.
private struct DuplicateBox: View {
    @Environment(MacState.self) private var state
    @Environment(MacPersonal.self) private var personal
    @Inbox private var inbox
    let burst: DuplicateBurst

    var body: some View {
        InspectorHeading("Possible duplicate", first: true)
        RowBox {
            VStack(alignment: .leading, spacing: 0) {
                Text("\(burst.messages.count) emails in \(max(0.1, burst.span).formatted(.number.precision(.fractionLength(burst.span < 10 ? 1 : 0)))) seconds").bold().frame(height: 17.5)
                Text("Same recipient, content and workstation." + identity).type(11.5).lineSpacing(1.5).foregroundStyle(Look.muted).padding(.top, 2)
                    .fixedSize(horizontal: false, vertical: true)
                Timeline(burst: burst).frame(height: 58).padding(.top, 4).padding(.bottom, 8)
                Text("Check whether the job that sends this email ran more than once.").type(11.5).lineSpacing(1.5).foregroundStyle(Look.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 7) {
                Button("Compare", action: compare).buttonStyle(.mac(small: true))
                Button("Not a Duplicate", action: separate).buttonStyle(.mac(small: true))
            }
        }
    }

    private var identity: String {
        let ids = burst.messages.compactMap(\.messageID)
        guard ids.count == burst.messages.count else { return "" }
        return Set(ids).count == ids.count ? " Each has its own Message-ID." : Set(ids).count == 1 ? " They share one Message-ID." : " Some share a Message-ID."
    }

    private func compare() {
        state.compare = CompareRequest(before: burst.messages[0].id, after: burst.messages[1].id, title: inbox.subject(burst.messages[0]), duplicate: true, mode: .side)
    }

    private func separate() {
        let digest = burst.digest
        personal.separate.insert(digest)
        state.say("Marked as separate emails") { personal.separate.remove(digest) }
    }

    private struct Timeline: View {
        let burst: DuplicateBurst
        var body: some View {
            let start = burst.messages[0].capturedAt
            Canvas { context, size in
                let scale = size.width / 250
                func x(_ message: Message) -> CGFloat { 20 + 204 * message.capturedAt.timeIntervalSince(start) / max(0.001, burst.span) }
                var line = Path()
                line.move(to: CGPoint(x: 14 * scale, y: 26)); line.addLine(to: CGPoint(x: 236 * scale, y: 26))
                context.stroke(line, with: .color(Look.wash2), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                var labelled = -CGFloat.infinity
                let last = burst.messages.count - 1
                for (index, message) in burst.messages.enumerated() {
                    let at = x(message)
                    context.fill(Path(ellipseIn: CGRect(x: at * scale - 6.5, y: 19.5, width: 13, height: 13)), with: .color(Look.dynamic(0xD98A00, 0xD98A00)))
                    // Close copies share a label rather than print over it.
                    guard at - labelled >= 38, index == last || 224 - at >= 38 || index == 0 else { continue }
                    labelled = at
                    let middle = min(220, max(24, at)) * scale, time = message.capturedAt.timeIntervalSince(start)
                    context.draw(Text(index == 0 ? "0" : time.formatted(.number.precision(.fractionLength(2))) + " s").font(.system(size: 10.5)).foregroundStyle(Look.muted), at: CGPoint(x: middle, y: 44.5))
                    if let ending = Stacks.ending(message) { context.draw(Text(ending).font(.system(size: 10.5)).foregroundStyle(Look.muted), at: CGPoint(x: middle, y: 8.5)) }
                }
            }
            .accessibilityElement().accessibilityLabel("Sent at " + burst.messages.map { "\($0.capturedAt.timeIntervalSince(start).formatted(.number.precision(.fractionLength(2)))) seconds" }.joined(separator: ", "))
        }
    }
}
#endif
