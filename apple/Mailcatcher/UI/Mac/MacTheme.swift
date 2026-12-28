#if os(macOS)
import SwiftUI

// Colours, sizes and controls from the approved mock-up
// (build/next-update/src/style.css). One CSS pixel is one point.
enum Look {
    static let base = dynamic(0xFFFFFF, 0x1E1E20)
    static let bar = dynamic(0xF1F1F4, 0x29292C)
    static let pop = dynamic(0xFBFBFD, 0x303034)
    static let ink = dynamic(0x1D1D1F, 0xF3F3F5)
    static let muted = dynamic(0x64646B, 0xB0B0B7)
    static let hint = dynamic(0x75757C, 0x9D9DA5)
    static let edge = dynamic(0x000000, 0xFFFFFF, 0x17 / 255, 0x1C / 255)
    static let wash = dynamic(0x767680, 0xA5A5B0, 0x1A / 255, 0x1C / 255)
    static let wash2 = dynamic(0x767680, 0xA5A5B0, 0x29 / 255, 0x30 / 255)
    static let selection = dynamic(0x007AFF, 0x3A91FF, 0x1C / 255, 0x2E / 255)
    static let accent = dynamic(0x007AFF, 0x0A84FF)
    static let blue = dynamic(0x0062D1, 0x6BB3FF)
    static let warn = dynamic(0xA34F00, 0xFFB057)
    static let red = dynamic(0xC4271D, 0xFF7B72)
    static let green = dynamic(0x1B7A37, 0x5FD281)
    static let dot = dynamic(0x2ABA50, 0x2ABA50)
    static let button = dynamic(0xFFFFFF, 0x4B4B50)
    static let buttonEdge = dynamic(0x000000, 0xFFFFFF, 0x1F / 255, 0x14 / 255)
    static let shade = dynamic(0x141526, 0x000000, 0x2E / 255, 0xAA / 255)
    static let amber = dynamic(0xE99A1A, 0xE99A1A)
    static let star = dynamic(0xD99100, 0xD99100)
    static let box = dynamic(0x767680, 0xFFFFFF, 0x1A / 255, 0x0D / 255)

    static func dynamic(_ light: UInt32, _ dark: UInt32, _ lightAlpha: Double = 1, _ darkAlpha: Double = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let night = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSColor(hex: night ? dark : light, alpha: night ? darkAlpha : lightAlpha)
        })
    }

    static func hex(_ text: String) -> Color? {
        guard text.count == 7, text.hasPrefix("#"), let value = UInt32(text.dropFirst(), radix: 16) else { return nil }
        return Color(nsColor: NSColor(hex: value, alpha: 1))
    }

    /// Text in a colour someone chose, lightened in dark mode like `.pill`.
    static func tinted(_ color: Color, dark: Bool) -> Color {
        guard dark, let mixed = NSColor(color).usingColorSpace(.sRGB)?.blended(withFraction: 0.45, of: .white) else { return color }
        return Color(nsColor: mixed)
    }

    static let sidebarWidth: CGFloat = 200
    static let listWidth: CGFloat = 272
    static let tightListWidth: CGFloat = 250
    static let inspectorWidth: CGFloat = 292
    /// Below this window width only one side column fits beside the reader.
    static let tight: CGFloat = 1000
}

extension NSColor {
    convenience init(hex: UInt32, alpha: Double) {
        self.init(srgbRed: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255, alpha: alpha)
    }
}

extension View {
    /// `font` in CSS pixels with the mock-up's exact weight.
    func type(_ size: CGFloat, _ weight: Font.Weight = .regular, tracking: CGFloat = 0) -> some View {
        font(.system(size: size, weight: weight)).tracking(tracking)
    }

    func hoverWash(_ radius: CGFloat = 7, on: Bool = false, selected: Color = Look.selection) -> some View {
        modifier(HoverWash(radius: radius, on: on, selected: selected))
    }

    func topEdge() -> some View { overlay(alignment: .top) { Look.edge.frame(height: 1) } }
    func bottomEdge() -> some View { overlay(alignment: .bottom) { Look.edge.frame(height: 1) } }
    func leadingEdge() -> some View { overlay(alignment: .leading) { Look.edge.frame(width: 1) } }
    func trailingEdge() -> some View { overlay(alignment: .trailing) { Look.edge.frame(width: 1) } }

    /// The card used by popovers, menus and panels.
    func popCard(_ radius: CGFloat = 12) -> some View {
        // On the card, not the whole view, or every control inside casts one too.
        background {
            RoundedRectangle(cornerRadius: radius).fill(Look.pop)
                .shadow(color: Look.shade, radius: 19, y: 12).shadow(color: .black.opacity(0.11), radius: 3.5, y: 2)
        }
        .overlay { RoundedRectangle(cornerRadius: radius).strokeBorder(Look.buttonEdge, lineWidth: 0.5) }
    }

    /// Animates only when the Mac allows motion.
    func calm<V: Equatable>(_ animation: Animation, value: V) -> some View { modifier(Calm(animation: animation, value: value)) }
}

private struct Calm<V: Equatable>: ViewModifier {
    let animation: Animation
    let value: V
    @Environment(\.accessibilityReduceMotion) private var reduce
    func body(content: Content) -> some View { content.animation(reduce ? nil : animation, value: value) }
}

private struct HoverWash: ViewModifier {
    let radius: CGFloat
    let on: Bool
    let selected: Color
    @State private var hovered = false
    func body(content: Content) -> some View {
        content
            .background(on ? selected : hovered ? Look.wash : .clear, in: .rect(cornerRadius: radius))
            .onHover { hovered = $0 }
    }
}

/// `.btn`, `.btn.pri`, `.btn.sm`, `.btn.red`
struct MacButtonStyle: ButtonStyle {
    var primary = false
    var small = false
    var destructive = false
    var fill = false
    var leading = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var scheme
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) { configuration.label }
            .labelStyle(MacLabelStyle())
            .font(.system(size: small ? 11.5 : 12.5, weight: leading ? .regular : .medium))
            .foregroundStyle(primary ? .white : destructive ? Look.red : Look.ink)
            .lineLimit(1)
            .padding(.horizontal, small ? 8 : 11)
            .frame(maxWidth: fill ? .infinity : nil, minHeight: small ? 21 : 25, maxHeight: small ? 21 : 25, alignment: leading ? .leading : .center)
            .background { RoundedRectangle(cornerRadius: small ? 6 : 7).fill(primary ? Look.accent : Look.button).shadow(color: .black.opacity(0.11), radius: 0.75, y: 1) }
            .overlay { if !primary { RoundedRectangle(cornerRadius: small ? 6 : 7).strokeBorder(Look.buttonEdge, lineWidth: 0.5) } }
            .brightness((hovered || configuration.isPressed) && enabled ? (scheme == .dark ? 0.06 : -0.035) : 0)
            .opacity(enabled ? 1 : 0.45)
            .contentShape(.rect(cornerRadius: 7))
            .onHover { hovered = $0 }
            .fixedSize(horizontal: !fill, vertical: true)
    }
}

extension ButtonStyle where Self == MacButtonStyle {
    static var mac: MacButtonStyle { .init() }
    static func mac(primary: Bool = false, small: Bool = false, destructive: Bool = false, fill: Bool = false, leading: Bool = false) -> MacButtonStyle {
        .init(primary: primary, small: small, destructive: destructive, fill: fill, leading: leading)
    }
}

private struct MacLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) { configuration.icon.font(.system(size: 12)); configuration.title }
    }
}

/// `.ib`: a 26 point icon button.
struct IconButton: View {
    let title: LocalizedStringKey
    let symbol: String
    var on = false
    var tint: Color?
    var size: CGFloat = 15
    var action: () -> Void
    @Environment(\.isEnabled) private var enabled

    init(_ title: LocalizedStringKey, _ symbol: String, on: Bool = false, tint: Color? = nil, size: CGFloat = 15, action: @escaping () -> Void) {
        self.title = title; self.symbol = symbol; self.on = on; self.tint = tint; self.size = size; self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size)).foregroundStyle(tint ?? (on ? Look.blue : Look.muted))
                .frame(width: 26, height: 26).contentShape(.rect)
        }
        .buttonStyle(.plain).hoverWash(7, on: on).opacity(enabled ? 1 : 0.4)
        .accessibilityLabel(title).help(title)
    }
}

/// `.lk`
struct LinkButtonStyle: ButtonStyle {
    var color: Color = Look.blue
    var size: CGFloat = 13
    @State private var hovered = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: size, weight: .medium)).foregroundStyle(color).underline(hovered)
            .lineLimit(1).contentShape(.rect).onHover { hovered = $0 }.opacity(configuration.isPressed ? 0.7 : 1)
    }
}

extension ButtonStyle where Self == LinkButtonStyle {
    static var macLink: LinkButtonStyle { .init() }
    static func macLink(_ size: CGFloat, color: Color = Look.blue) -> LinkButtonStyle { .init(color: color, size: size) }
}

/// `.seg`: text or symbols, optionally filling the width.
struct Segments<Value: Hashable>: View {
    struct Item: Identifiable {
        let value: Value
        var title = ""
        var symbol: String?
        var badge = ""
        var id: Value { value }
    }
    let items: [Item]
    @Binding var selection: Value
    var fill = false
    var none = false

    var body: some View {
        HStack(spacing: 1) {
            ForEach(items) { item in
                let on = !none && item.value == selection
                Button { selection = item.value } label: {
                    HStack(spacing: 5) {
                        if let symbol = item.symbol { Image(systemName: symbol).font(.system(size: 12.5)) } else { Text(item.title) }
                        if !item.badge.isEmpty { Text(item.badge).foregroundStyle(Look.muted) }
                    }
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(on ? Look.ink : Look.muted).lineLimit(1).fixedSize()
                    .padding(.horizontal, fill ? 3 : 9).frame(maxWidth: fill ? .infinity : nil).frame(height: 21)
                    .background { if on { RoundedRectangle(cornerRadius: 6).fill(Look.button).shadow(color: .black.opacity(0.17), radius: 1.25, y: 1) } }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain).accessibilityLabel(item.title).accessibilityAddTraits(on ? .isSelected : []).help(item.title)
            }
        }
        .padding(2).background(Look.wash2, in: .rect(cornerRadius: 8)).fixedSize(horizontal: !fill, vertical: true)
    }
}

/// `.pill`
struct Pill: View {
    let text: String
    var symbol: String?
    var color: Color = Look.muted
    var height: CGFloat = 19
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).font(.system(size: 10.5, weight: .semibold)) }
            if !text.isEmpty { Text(text) }
        }
        .font(.system(size: 11, weight: .semibold)).lineLimit(1)
        .foregroundStyle(color == Look.muted ? color : Look.tinted(color, dark: scheme == .dark))
        .padding(.horizontal, 7).frame(height: height)
        .background((color == Look.muted ? Color(nsColor: NSColor(hex: 0x777780, alpha: 1)) : color).opacity(0.13), in: .rect(cornerRadius: 5))
        .fixedSize()
    }
}

/// `.box`: rows on a soft card with inset dividers. Each direct child is a row.
struct RowBox<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        _VariadicView.Tree(Rows()) { content }
            .background(Look.box, in: .rect(cornerRadius: 9)).clipShape(.rect(cornerRadius: 9))
    }

    private struct Rows: _VariadicView_MultiViewRoot {
        func body(children: _VariadicView.Children) -> some View {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(children) { row in
                    row.padding(.horizontal, 11).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
                        .overlay(alignment: .top) { if row.id != children.first?.id { Look.edge.frame(height: 1).padding(.leading, 11) } }
                }
            }
        }
    }
}

/// `input.tx` and `textarea.tx`
struct FieldStyle: ViewModifier {
    var height: CGFloat?
    @FocusState private var focused: Bool
    func body(content: Content) -> some View {
        content.textFieldStyle(.plain).font(.system(size: 12.5)).focused($focused)
            .padding(.horizontal, 7).padding(.vertical, 4).frame(height: height)
            .background(Look.base, in: .rect(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Look.buttonEdge, lineWidth: 1) }
            .overlay { if focused { RoundedRectangle(cornerRadius: 7).stroke(Look.accent.opacity(0.5), lineWidth: 3).padding(-1.5) } }
    }
}

extension View {
    func macField(height: CGFloat? = nil) -> some View { modifier(FieldStyle(height: height)) }
}

/// `.st`: online, offline or busy.
struct StatusDot: View {
    enum State { case on, off, waiting }
    let state: State
    var body: some View {
        Circle().fill(state == .on ? Look.dot : state == .waiting ? Look.amber : .clear)
            .overlay { if state == .off { Circle().strokeBorder(Look.hint, lineWidth: 1.5) } }
            .frame(width: 7, height: 7)
            .accessibilityLabel(state == .on ? "Online" : state == .off ? "Offline" : "Busy")
    }
}

struct Keys: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(.system(size: 11, weight: .medium)).tracking(0.5).foregroundStyle(Look.hint).fixedSize() }
}

struct Spinner: View {
    var size: CGFloat = 15
    @State private var turning = false
    @Environment(\.accessibilityReduceMotion) private var reduce
    var body: some View {
        Circle().stroke(Look.wash2, lineWidth: 2)
            .overlay { Circle().trim(from: 0, to: 0.25).stroke(Look.accent, style: .init(lineWidth: 2, lineCap: .round)).rotationEffect(.degrees(turning ? 360 : 0)) }
            .frame(width: size, height: size)
            .animation(reduce ? nil : .linear(duration: 0.8).repeatForever(autoreverses: false), value: turning)
            .onAppear { turning = true }.accessibilityLabel("Working")
    }
}

/// `.dim` with a `.sheet` on top. Anything that covers the window uses this.
struct Panel<Content: View>: View {
    var width: CGFloat
    var height: CGFloat?
    var top: CGFloat = 48
    var dim = 0.17
    var close: (() -> Void)?
    @ViewBuilder var content: Content
    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(dim).contentShape(.rect).onTapGesture { close?() }.accessibilityHidden(true)
            VStack(spacing: 0) { content }
                .frame(width: width, height: height).background(Look.pop).clipShape(.rect(cornerRadius: 13))
                .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(Look.buttonEdge, lineWidth: 0.5) }
                .shadow(color: .black.opacity(0.3), radius: 30, y: 22)
                .padding(.top, top)
                .transition(.offset(y: -14).combined(with: .opacity))
        }
        .onExitCommand { close?() }
        .accessibilityAddTraits(.isModal)
    }
}
#endif
