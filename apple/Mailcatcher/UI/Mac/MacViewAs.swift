#if os(macOS)
import SwiftUI

/// `.vas`: how the email looks somewhere else.
struct ViewAsStrip: View {
    @Environment(MacState.self) private var state
    @State private var moving: Task<Void, Never>?

    var body: some View {
        @Bindable var state = state
        let view = state.view
        StripLayout {
            Segments(items: [.init(value: ViewAs.Device?.some(.fit), title: "Fit"), .init(value: .desktop, title: "Desktop", symbol: "display"),
                             .init(value: .tablet, title: "Tablet", symbol: "ipad"), .init(value: .phone, title: "Phone", symbol: "iphone")],
                     // A width someone dragged to isn't any of them.
                     selection: Binding { view.width == nil || moving != nil ? view.device : nil } set: { if let device = $0 { choose(device) } })
            Segments(items: [.init(value: ViewAs.Look.light, title: "Light", symbol: "sun.max"), .init(value: .dark, title: "Dark", symbol: "moon"),
                             .init(value: .both, title: "Both", symbol: "circle.lefthalf.filled")],
                     selection: Binding { view.look } set: { state.view.look = $0; state.view.inbox = false })
            IconButton("Images Off", "photo", on: !view.images, size: 13.5) { state.view.images.toggle() }.accessibilityValue(view.images ? "Off" : "On")
            HStack(spacing: 5) {
                Image(systemName: "textformat.size").font(.system(size: 13)).foregroundStyle(Look.muted).accessibilityHidden(true)
                InboxSelect(title: "Text size", options: [100, 125, 150, 200].map { .init(String($0), "\($0)%") },
                            selection: Binding { String(view.zoom) } set: { state.view.zoom = Int($0) ?? 100 }, fill: false)
            }
            .help("Text size")
            Button("In the Inbox") { state.view.inbox.toggle() }.buttonStyle(InboxLookButton(on: view.inbox)).accessibilityAddTraits(view.inbox ? .isSelected : [])
            Text("Simulated").type(11.5).foregroundStyle(Look.muted)
        }
        .padding(.horizontal, 12).padding(.vertical, 6).background(Look.bar).bottomEdge()
        .onDisappear { moving?.cancel() }
    }

    /// Slides to the new width, so it's clear where the layout changes.
    private func choose(_ device: ViewAs.Device) {
        let pane = state.mainWidth - 40, fit = min(620, pane)
        let from = state.view.width ?? state.view.device.width ?? fit, to = device.width ?? fit
        state.view.inbox = false
        state.view.device = device
        moving?.cancel()
        moving = Tween.run(0.3) { part in
            state.view.width = part < 1 ? from + (to - from) * part : nil
            if part >= 1 { moving = nil }
        }
    }
}

private struct InboxLookButton: ButtonStyle {
    let on: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.type(11.5, .medium).foregroundStyle(on ? Look.blue : Look.ink).padding(.horizontal, 8).frame(height: 21)
            .background(on ? Look.selection : Look.button, in: .rect(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Look.buttonEdge, lineWidth: 0.5) }
            .shadow(color: .black.opacity(on ? 0 : 0.11), radius: 0.75, y: 1).fixedSize().contentShape(.rect)
    }
}

/// Wraps like the mock-up's flex row. The last item keeps to the right.
private struct StripLayout: Layout {
    private let gap: CGFloat = 8
    private func rows(_ width: CGFloat, _ sizes: [CGSize]) -> [Range<Int>] {
        var rows = [Range<Int>](), start = 0, x: CGFloat = 0
        for (index, size) in sizes.enumerated() {
            if index > start, x + size.width > width + 0.5 { rows.append(start..<index); start = index; x = 0 }
            x += size.width + gap
        }
        return rows + [start..<sizes.count]
    }
    private func height(_ row: Range<Int>, _ sizes: [CGSize]) -> CGFloat { sizes[row].map(\.height).max() ?? 0 }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }, width = proposal.width ?? 600, rows = rows(width, sizes)
        return CGSize(width: width, height: rows.reduce(0) { $0 + height($1, sizes) } + gap * CGFloat(rows.count - 1))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        var y = bounds.minY
        for row in rows(bounds.width, sizes) {
            let tall = height(row, sizes)
            var x = bounds.minX
            for index in row {
                if index == subviews.count - 1 { x = max(x, bounds.maxX - sizes[index].width) }
                subviews[index].place(at: CGPoint(x: x, y: y + (tall - sizes[index].height) / 2), proposal: .unspecified)
                x += sizes[index].width + gap
            }
            y += tall + gap
        }
    }
}

/// The email, drawn by one canvas that scrolls with everything around it.
struct MailStage: View {
    @Environment(MacState.self) private var state
    let message: Message
    /// Draws the other half of Both.
    @State private var other = CanvasController()
    /// The narrowest this email goes before something is cut off. Fit shows it
    /// smaller below that.
    @State private var least: CGFloat = 0
    @State private var pane: CGFloat = 0
    @State private var bottom: CGFloat = 0
    @State private var viewport: CGFloat = 0

    var body: some View {
        @Bindable var state = state
        let view = state.view, on = view.on, canvas = state.canvas
        let room = max(1, (pane > 0 ? pane : state.mainWidth) - (on ? 40 : 0))
        let want = on ? view.width ?? view.device.width ?? min(620, room) : max(room, least)
        let scale = min(1, room / want), size = CGSize(width: want * scale, height: max(1, canvas.height * scale))
        let radius: CGFloat = !on ? 0 : want < 480 ? 20 : 6
        ScrollView {
            ZStack(alignment: .topLeading) {
                MailCanvas(html: message.page, styles: message.styles, style: style(dark: on && view.look == .dark), controller: canvas, layout: want, scrolls: false)
                    .accessibilityLabel(state.privacy ? "Hidden email" : "Email")
                if on, view.look == .both {
                    MailCanvas(html: message.page, styles: message.styles, style: style(dark: true), controller: other, layout: want, scrolls: false, passive: true)
                        .mask(alignment: .trailing) { Rectangle().frame(width: size.width * (1 - view.split)) }
                        .accessibilityHidden(true)
                }
            }
            .frame(width: size.width, height: size.height)
            .overlay { MacFixLayer(message: message) }
            .background(on ? Look.base : .clear).clipShape(.rect(cornerRadius: radius))
            .overlay(alignment: .topLeading) {
                if on, view.look == .both { SplitDivider(split: $state.view.split, label: "Divider between light and dark", size: size, space: "email", scale: scale) }
            }
            .coordinateSpace(.named("email"))
            .background { if on { RoundedRectangle(cornerRadius: radius).fill(Look.base).shadow(color: .black.opacity(0.1), radius: 9, y: 5) } }
            .overlay { if on { RoundedRectangle(cornerRadius: radius).stroke(Look.edge, lineWidth: 1).allowsHitTesting(false) } }
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("stage")).maxY } action: { bottom = $0 }
            .padding(.top, on ? 14 : 0).padding(.bottom, on ? 26 : 0)
            // Without a minimum of zero, the email's own width would stop the
            // column from ever getting narrower.
            .frame(minWidth: 0, maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { pane = $0 }
        }
        .coordinateSpace(.named("stage"))
        .overlay { if on { grip(want, size, room) } }
        .overlay(alignment: .bottom) { if on { width(want, scale) } }
        .overlay(alignment: .bottom) { if state.privacy { cover.padding(.bottom, max(on ? 46 : 14, viewport - bottom)) } }
        .background(on ? Look.bar : Look.base)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewport = $0 }
        .onChange(of: canvas.needs, initial: true) { _, needs in
            if !on, let needs, needs > least { least = min(needs, 1600) }
        }
        .onChange(of: message.id) { least = 0 }
        .onChange(of: on) { least = 0 }
    }

    private func style(dark: Bool) -> CanvasStyle {
        let view = state.view
        return CanvasStyle(dark: dark, images: !view.on || view.images, zoom: view.on ? view.zoom : 100, privacy: state.privacy,
                           fixes: state.previewFix ? Self.fixes(message, for: state.finding) : [:], marks: Self.marks(state) + MacAgents.shared.pins(for: message.id), pick: state.fixing)
    }

    /// Only a style for the canvas. The captured email stays as it arrived.
    static func fixes(_ message: Message, for key: String?) -> [String: [String: String]] {
        var fixes = [String: [String: String]]()
        for finding in message.findings ?? [] where finding.key == key && finding.fixable {
            guard let color = finding.detail?["suggested"], Contrast.luminance(color) != nil else { continue }
            for path in finding.places { fixes[path] = ["color": color] }
        }
        return fixes
    }

    /// A contrast outline turns green once its text passes.
    static func marks(_ state: MacState) -> [MailMark] {
        state.marks.map { mark in
            var mark = mark
            if mark.contrast, state.previewFix { mark.color = 0x1B7A37 }
            return mark
        }
    }

    private func width(_ want: CGFloat, _ scale: CGFloat) -> some View {
        FloatingLabel {
            Text("\(Int(want.rounded())) px wide" + (scale < 0.999 ? ", shown at \(Int((scale * 100).rounded()))%" : "")).monospacedDigit()
            if let cut = state.canvas.cut { Text(cut.sentence).bold().foregroundStyle(Look.warn) }
        }
        .padding(.bottom, 10).allowsHitTesting(false).accessibilityElement(children: .combine)
    }

    private var cover: some View {
        FloatingLabel(radius: 9, insets: EdgeInsets(top: 7, leading: 12, bottom: 7, trailing: 12)) {
            Image(systemName: "eye.slash").font(.system(size: 12))
            Text("Hidden. Press and hold a value to reveal it.")
        }
        .allowsHitTesting(false)
    }

    /// The frame stays centred, so its edge moves half as far as its width. The
    /// bar sits halfway down the part of the email you can see, and stays there
    /// while a long email scrolls.
    private func grip(_ want: CGFloat, _ shown: CGSize, _ room: CGFloat) -> some View {
        GeometryReader { stage in
            let middle = stage.size.width / 2, most = max(room, 420), tall = stage.size.height
            GripBar()
                .position(x: 7, y: shown.height + 40 > tall ? tall / 2 : 14 + shown.height / 2).frame(width: 14, height: tall)
                .modifier(DragHandle(label: "Preview width", value: "\(Int(want.rounded())) pixels", space: "grip",
                                     drag: { state.view.width = min(most, max(320, abs($0.x - 8 - middle) * 2)) },
                                     nudge: { state.view.width = min(most, max(320, (want + $0).rounded())) }))
                .help("Drag to resize").offset(x: middle + shown.width / 2 + 1)
        }
        .coordinateSpace(.named("grip"))
    }
}

private struct GripBar: View {
    @Environment(\.handleKeyed) private var keyed
    @State private var hovered = false
    var body: some View {
        Capsule().fill(hovered || keyed ? Look.accent : Look.hint).frame(width: 5, height: 42).frame(width: 14).contentShape(.rect).onHover { hovered = $0 }
    }
}

extension CutOff {
    var sentence: String {
        switch self {
        case .price: "The price table is cut off"
        case .table: "A table is cut off"
        case .picture: "A picture is cut off"
        case .button: "A button is cut off"
        case .part: "Part of the email is cut off"
        }
    }
}

extension Finding {
    /// Every element this finding is about.
    var places: [String] {
        let all = detail?["paths"]?.split(separator: " ").map(String.init) ?? []
        return all.isEmpty ? [path].compactMap { $0 }.filter { !$0.isEmpty } : all
    }
}
#endif
