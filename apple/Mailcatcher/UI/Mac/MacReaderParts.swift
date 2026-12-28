#if os(macOS)
import SwiftUI
import UniformTypeIdentifiers

// Small pieces the reader, inspector, comparison and Quick Look share.

/// WCAG 2 contrast. The same maths as `internal/capture/colors.go`.
enum Contrast {
    static func luminance(_ hex: String) -> Double? {
        guard hex.count == 7, hex.hasPrefix("#"), let value = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        func linear(_ shift: UInt32) -> Double {
            let part = Double(value >> shift & 255) / 255
            return part <= 0.04045 ? part / 12.92 : pow((part + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(16) + 0.7152 * linear(8) + 0.0722 * linear(0)
    }

    static func ratio(_ a: String, _ b: String) -> Double? {
        guard let a = luminance(a), let b = luminance(b) else { return nil }
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// Rounds down, so 4.46 never reads as a pass at 4.5.
    static func label(_ ratio: Double) -> String { "\(tenth(ratio)):1" }
    static func need(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(0...1))) + ":1" }
    private static func tenth(_ value: Double) -> String { String(format: "%.1f", (value * 10 + 1e-9).rounded(.down) / 10) }
}

extension Font {
    /// CSS weight 650, which has no name in SwiftUI.
    static func heavy650(_ size: CGFloat, digits: Bool = false) -> Font {
        let weight = NSFont.Weight(0.35)
        return Font(digits ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight) : NSFont.systemFont(ofSize: size, weight: weight))
    }
}

extension Message {
    /// Addresses without display names, the way the toolbar shows them.
    static func addresses(in header: String) -> String {
        let found = header.matches(of: /<([^<>\s]+@[^<>\s]+)>/).map { String($0.1) }
        let bare = header.trimmingCharacters(in: .whitespacesAndNewlines)
        return found.isEmpty ? (bare.isEmpty ? "Undisclosed" : bare) : found.joined(separator: ", ")
    }

    /// A quote, order or invoice number worth copying, such as Q-2041.
    var quoted: String? {
        plainContent.firstMatch(of: /\b[A-Z]{1,8}-[0-9]{3,12}\b/).map { String($0.0) }
    }

    /// "482 913". Copy still copies the code without the space.
    static func spaced(_ code: String) -> String {
        guard code.allSatisfy(\.isNumber), code.count == 6 || code.count == 8 else { return code }
        let half = code.count / 2
        return "\(code.prefix(half)) \(code.suffix(half))"
    }

    /// The email as a page. Mail without HTML gets a plain one, so Privacy
    /// Mode, dark mode and every width work the same way.
    var page: String {
        guard html.isEmpty, !text.isEmpty else { return html }
        let safe = text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        return "<div style=\"white-space:pre-wrap;padding:18px 20px;font-size:13px;line-height:19px\">\(safe)</div>"
    }
}

/// Times in the reader. Today needs no date.
enum ReaderTime {
    static func short(_ date: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(date) { return time }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday, \(time)" }
        return date.formatted(.dateTime.day().month(.abbreviated)) + ", " + time
    }

    /// For a version in the middle of a sentence: "10:12 am", "yesterday", "22 Dec".
    static func day(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if Calendar.current.isDateInYesterday(date) { return "yesterday" }
        return date.formatted(.dateTime.day().month(.abbreviated))
    }

    static func exact(_ date: Date) -> String {
        date.formatted(.verbatim("\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits).\(secondFraction: .fractional(3))",
                                 timeZone: .current, calendar: .current))
    }
}

/// The email `selection` points at. Its summary shows at once and the rest
/// follows. Also opens a version kept in a template's history.
@MainActor @Observable
final class OpenMail {
    struct Request: Equatable { let source: String?; let labels: [String]?; let station: String? }
    private(set) var failure: String?
    private var source: String?
    private var full: Message?

    static func isVersion(_ source: String?) -> Bool { source?.hasPrefix("version:") == true }

    func request(_ source: String?, _ mailbox: Mailbox) -> Request {
        let summary = mailbox.messages.first { $0.id == source }
        return Request(source: source, labels: summary?.labels, station: summary?.workstation)
    }

    /// What is known now. `complete` is set once the whole email is here.
    func message(_ source: String?, _ mailbox: Mailbox) -> (message: Message, complete: Bool)? {
        guard let source else { return nil }
        let summary = mailbox.messages.first { $0.id == source }
        guard self.source == source, var full else { return summary.map { ($0, false) } }
        if let summary { full.project = summary.project; full.findings = summary.findings } else if !Self.isVersion(source) { return nil }
        return (full, true)
    }

    func load(_ source: String?, _ data: MacData) async {
        failure = nil
        guard let source else { self.source = nil; full = nil; return }
        do {
            let message = try await data.load(source)
            try Task.checkCancellation()
            full = message
            self.source = source
        } catch {
            if !Task.isCancelled { failure = error is CancellationError ? nil : error.localizedDescription }
        }
    }
}

/// Follows the mock-up's own easing, and jumps when motion is reduced.
@MainActor
enum Tween {
    static func run(_ seconds: Double, _ step: @escaping @MainActor (Double) -> Void) -> Task<Void, Never> {
        Task {
            guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return step(1) }
            let start = ContinuousClock.now
            while !Task.isCancelled {
                let part = min(1, (ContinuousClock.now - start) / .seconds(seconds))
                step(part < 0.5 ? 4 * part * part * part : 1 - pow(-2 * part + 2, 3) / 2)
                if part >= 1 { return }
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
    }
}

/// `text-wrap: balance`: lines of a heading end up about the same length. Give
/// it the heading, then the same words without a line limit to measure.
struct Balanced: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let view = subviews.first else { return .zero }
        let size = view.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width.map { $0.isFinite ? $0 : size.width } ?? size.width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let view = subviews.first else { return }
        let whole = subviews[subviews.count - 1]
        func tall(_ width: CGFloat) -> CGFloat { whole.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
        let height = view.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height
        var narrow = bounds.width / 2, wide = bounds.width
        // A heading that is cut short needs every point it can get.
        if height > view.sizeThatFits(.unspecified).height + 1, tall(bounds.width) < height + 0.5 {
            for _ in 0..<7 {
                let middle = (narrow + wide) / 2
                if tall(middle) > height + 0.5 { narrow = middle } else { wide = middle }
            }
        }
        if subviews.count > 1 { whole.place(at: bounds.origin, proposal: ProposedViewSize(width: wide, height: height)) }
        view.place(at: bounds.origin, proposal: ProposedViewSize(width: wide, height: height))
    }
}

/// `.chip`: what the subject row says about an email.
struct ReaderChip: View {
    let text: String
    let symbol: String
    var color: Color = Look.muted
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) { Image(systemName: symbol).font(.system(size: 12)).frame(width: 14); Text(text).type(12, .medium) }
                .foregroundStyle(color).lineLimit(1).fixedSize().frame(height: 16)
                .padding(.horizontal, 3).padding(.vertical, 1).contentShape(.rect)
        }
        .buttonStyle(.plain).hoverWash(5).padding(.horizontal, -3)
    }
}

/// A floating label over the email, such as its width.
struct FloatingLabel<Content: View>: View {
    var radius: CGFloat = 8
    var insets = EdgeInsets(top: 6, leading: 11, bottom: 6, trailing: 11)
    @ViewBuilder var content: Content
    var body: some View {
        HStack(spacing: 7) { content }.type(12).foregroundStyle(Look.ink).lineLimit(1).fixedSize().padding(insets)
            .background(Look.pop, in: .rect(cornerRadius: radius))
            .overlay { RoundedRectangle(cornerRadius: radius).strokeBorder(Look.buttonEdge, lineWidth: 0.5) }
            .shadow(color: Look.shade, radius: 5, y: 2)
    }
}

/// `.kv`: names on the left, values on the right.
struct Facts: View {
    struct Row: Identifiable {
        let name: String
        let value: String
        var secret = false
        var mono = false
        var id: String { name }
    }
    let rows: [Row]
    var body: some View {
        VStack(spacing: 6) {
            ForEach(rows) { row in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(row.name).foregroundStyle(Look.muted).fixedSize()
                    Spacer(minLength: 0)
                    Group { if row.secret { Masked(row.value) } else { Text(row.value) } }
                        .font(row.mono ? .system(size: 12, design: .monospaced) : .system(size: 12))
                        .multilineTextAlignment(.trailing).textSelection(.enabled)
                }
                .frame(minHeight: 16.2)
                .accessibilityElement(children: .combine)
            }
        }
        .type(12)
    }
}

/// `.ib2 h3`
struct InspectorHeading: View {
    let text: String
    var first = false
    init(_ text: String, first: Bool = false) { self.text = text; self.first = first }
    var body: some View {
        Text(text).font(.heavy650(12.5)).frame(height: 17).padding(.top, first ? 0 : 15).padding(.bottom, 5)
            .frame(maxWidth: .infinity, alignment: .leading).accessibilityAddTraits(.isHeader)
    }
}

/// `.fx`: the white card under a selected finding.
struct InspectorCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 7) { content }
            .type(12).lineSpacing(1).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 11).padding(.vertical, 9).frame(maxWidth: .infinity, alignment: .leading)
            .background(Look.base, in: .rect(cornerRadius: 9))
            .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(Look.buttonEdge, lineWidth: 0.5) }
            .padding(.leading, 5).padding(.top, 2).padding(.bottom, 7)
            .transition(.offset(y: -8).combined(with: .opacity))
    }
}

/// A line that shows more under it, such as "2 ignored in this template".
struct Disclosure<Content: View>: View {
    let title: String
    @Binding var open: Bool
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { open.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 8, weight: .semibold)).frame(width: 10)
                    Text(title).type(11.5)
                }
                .foregroundStyle(Look.muted).frame(height: 16).contentShape(.rect)
            }
            .buttonStyle(.plain).accessibilityValue(open ? "Expanded" : "Collapsed")
            if open { content }
        }
    }
}

/// Text and Source. A native text view stays quick with a long message and
/// brings Find with it.
struct TextPane: NSViewRepresentable {
    let text: String
    let label: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isEditable = false
        view.isRichText = false
        view.drawsBackground = false
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.textContainerInset = NSSize(width: 11, height: 14)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, view.string != text else { return }
        let lines = NSMutableParagraphStyle()
        lines.minimumLineHeight = 18
        lines.maximumLineHeight = 18
        view.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular), .foregroundColor: NSColor(Look.ink), .paragraphStyle: lines
        ]))
        view.setAccessibilityLabel(label)
        view.scroll(.zero)
    }
}

/// Writes only where someone chose, and never opens what it wrote.
@MainActor
enum FileSaver {
    static func save(_ data: Data, as name: String, _ state: MacState) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.canCreateDirectories = true
        present(panel) { url in
            try data.write(to: url, options: .atomic)
            state.say("Saved to \(folder(url.deletingLastPathComponent()))")
        }
    }

    static func save(_ files: [Attachment], _ state: MacState) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Save Here"
        present(panel) { url in
            let ready = files.filter { $0.data != nil }
            for file in ready { try file.data?.write(to: free(file.fileName, in: url), options: .withoutOverwriting) }
            state.say("\(ready.count) \(ready.count == 1 ? "file" : "files") saved to \(folder(url))")
        }
    }

    /// "terms 2.pdf" when there is already a "terms.pdf".
    static func free(_ name: String, in folder: URL) -> URL {
        let base = (name as NSString).deletingPathExtension, kind = (name as NSString).pathExtension
        for number in 1..<1000 {
            let next = number == 1 ? name : kind.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(kind)"
            let url = folder.appending(component: next)
            if !FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return folder.appending(component: UUID().uuidString + (kind.isEmpty ? "" : "." + kind))
    }

    private static func folder(_ url: URL) -> String { FileManager.default.displayName(atPath: url.path) }

    private static func present(_ panel: NSSavePanel, _ write: @escaping @MainActor (URL) throws -> Void) {
        let done: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            do { try write(url) } catch { NSApp.presentError(error) }
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow { panel.beginSheetModal(for: window, completionHandler: done) } else { panel.begin(completionHandler: done) }
    }
}

/// Moves with the pointer or the arrow keys. Used by both dividers and the
/// width handle.
struct DragHandle: ViewModifier {
    let label: String
    let value: String
    let space: String
    let drag: (CGPoint) -> Void
    /// -1 for left and 1 for right.
    let nudge: (CGFloat) -> Void
    @FocusState private var focused: Bool
    /// The keyboard is moving it, not the pointer.
    @State private var typing = false

    func body(content: Content) -> some View {
        content.environment(\.handleKeyed, focused && typing).contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(space)).onChanged { typing = false; drag($0.location) })
            .onContinuousHover { phase in if case .active = phase { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() } }
            .focusable().focused($focused).focusEffectDisabled()
            // A click focuses it too, so only a key counts.
            .onChange(of: focused) { typing = focused && NSApp.currentEvent?.type == .keyDown }
            .onKeyPress(.leftArrow) { typing = true; nudge(-1); return .handled }
            .onKeyPress(.rightArrow) { typing = true; nudge(1); return .handled }
            .accessibilityElement().accessibilityLabel(label).accessibilityValue(value)
            .accessibilityAdjustableAction { nudge($0 == .increment ? 1 : -1) }
    }
}

extension EnvironmentValues {
    /// Turns the part you'd grab blue while the arrow keys move it. A ring would
    /// go round the whole strip, which is as tall as the email.
    @Entry var handleKeyed = false
}

/// `.wipe`: the line between two pictures of the same email.
struct SplitDivider: View {
    @Binding var split: CGFloat
    let label: String
    let size: CGSize
    let space: String
    /// Shrinks with an email drawn smaller, so the knob covers no more of it.
    var scale: CGFloat = 1
    var body: some View {
        let knob = max(18, 30 * scale)
        ZStack(alignment: .top) {
            Rectangle().fill(.white).frame(width: 2).shadow(color: .black.opacity(0.33), radius: 4)
                .overlay { Rectangle().strokeBorder(.black.opacity(0.33), lineWidth: 0.5).padding(-0.5) }
            SplitKnob(size: knob).padding(.top, min(170 * scale, max(0, size.height - 40)))
        }
        .frame(width: 30, height: size.height)
        .modifier(DragHandle(label: label, value: "\(Int((split * 100).rounded())) percent", space: space,
                             drag: { split = min(0.98, max(0.02, $0.x / max(1, size.width))) },
                             nudge: { split = min(0.98, max(0.02, split + $0 * 0.02)) }))
        .offset(x: split * size.width - 15)
    }
}

private struct SplitKnob: View {
    @Environment(\.handleKeyed) private var keyed
    let size: CGFloat
    var body: some View {
        Circle().fill(.white).shadow(color: .black.opacity(0.4), radius: 3, y: 1).frame(width: size, height: size)
            .overlay { Image(systemName: "chevron.left.chevron.right").font(.system(size: size * 0.4, weight: .bold)).foregroundStyle(keyed ? Look.accent : Color(white: 0.2)) }
    }
}

/// Plain keys for a panel that covers the window, wherever the cursor was
/// before it opened. Keys in other windows are left alone.
struct KeyWatcher: ViewModifier {
    /// True when the key was used.
    let press: (NSEvent) -> Bool
    @State private var monitor: Any?
    @State private var home = Home()

    final class Home { weak var view: NSView? }

    func body(content: Content) -> some View {
        content.background(Probe(home: home))
            .onAppear {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [home] event in
                    guard let window = home.view?.window, event.window === window, window.attachedSheet == nil else { return event }
                    return press(event) ? nil : event
                }
            }
            .onDisappear { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
    }

    private struct Probe: NSViewRepresentable {
        let home: Home
        func makeNSView(context: Context) -> NSView { let view = NSView(); home.view = view; return view }
        func updateNSView(_ view: NSView, context: Context) { home.view = view }
    }
}
#endif
