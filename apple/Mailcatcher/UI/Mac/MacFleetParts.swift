#if os(macOS)
import SwiftUI

// Controls the fleet, journey, template and test views share.

/// `select.sel`: a real menu in the mock-up's compact control.
struct FleetSelect<Value: Hashable>: View {
    let title: String
    let options: [(value: Value, label: String)]
    @Binding var selection: Value
    var height: CGFloat = 24
    var fill = false

    var body: some View {
        Menu {
            Picker(title, selection: $selection) { ForEach(options, id: \.value) { Text($0.label).tag($0.value) } }
                .pickerStyle(.inline).labelsHidden()
        } label: {
            HStack(spacing: 7) {
                Text(label).lineLimit(1)
                if fill { Spacer(minLength: 0) }
                Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .bold))
            }
            .font(.system(size: 12)).foregroundStyle(Look.ink)
            .padding(.leading, 10).padding(.trailing, 7).frame(maxWidth: fill ? .infinity : nil).frame(height: height)
            .background(Look.button, in: .rect(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Look.buttonEdge, lineWidth: 0.5) }
            .shadow(color: .black.opacity(0.11), radius: 0.75, y: 1).contentShape(.rect(cornerRadius: 6))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize(horizontal: !fill, vertical: true)
        .accessibilityLabel(title).accessibilityValue(label)
    }
    private var label: String { options.first { $0.value == selection }?.label ?? "" }
}

/// `.ck` and `.ck.rd`. The whole row is the target, like a label in the mock-up.
struct FleetCheck: ToggleStyle {
    var round = false
    var spacing: CGFloat = 10
    func makeBody(configuration: Configuration) -> some View {
        Button { if !round || !configuration.isOn { configuration.isOn.toggle() } } label: {
            HStack(spacing: spacing) {
                mark(configuration.isOn).frame(width: 15, height: 15)
                configuration.label.frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }

    @ViewBuilder private func mark(_ on: Bool) -> some View {
        let shape = round ? AnyInsettableShape(Circle()) : AnyInsettableShape(RoundedRectangle(cornerRadius: 4))
        if on {
            shape.fill(Look.accent).overlay {
                if round { Circle().fill(.white).frame(width: 5.5, height: 5.5) }
                else { Image(systemName: "checkmark").font(.system(size: 8.5, weight: .heavy)).foregroundStyle(.white) }
            }
        } else { shape.strokeBorder(Look.hint, lineWidth: 1) }
    }
}

private struct AnyInsettableShape: InsettableShape {
    private let make: @Sendable (CGRect, CGFloat) -> Path
    private var inset: CGFloat = 0
    init<S: InsettableShape>(_ shape: S) { make = { shape.inset(by: $1).path(in: $0) } }
    func path(in rect: CGRect) -> Path { make(rect, inset) }
    func inset(by amount: CGFloat) -> Self { var next = self; next.inset += amount; return next }
}

/// `.kv`: names on the left, values on the right.
struct FleetFactList: View {
    struct Fact: Identifiable {
        let name: String
        let value: String
        var warn = false
        var id: String { name }
        init(_ name: String, _ value: String, warn: Bool = false) { self.name = name; self.value = value; self.warn = warn }
    }
    let facts: [Fact]
    var body: some View {
        VStack(spacing: 6) {
            ForEach(facts) { fact in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(fact.name).foregroundStyle(Look.muted).fixedSize()
                    Text(fact.value).foregroundStyle(fact.warn ? Look.warn : Look.ink).frame(maxWidth: .infinity, alignment: .trailing)
                        .multilineTextAlignment(.trailing).textSelection(.enabled)
                }
                .frame(minHeight: 16.2).accessibilityElement(children: .combine)
            }
        }
        .type(12)
    }
}

/// `.ib2 h3`
struct FleetHeading: View {
    let text: String
    var first = false
    init(_ text: String, first: Bool = false) { self.text = text; self.first = first }
    var body: some View {
        Text(text).type(12.5, .semibold).frame(minHeight: 17).padding(.top, first ? 0 : 15).padding(.bottom, 5).accessibilityAddTraits(.isHeader)
    }
}

/// The header and footer every sheet has.
struct FleetSheetHeader: View {
    let title: String
    var detail: String?
    var close: (() -> Void)?
    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).type(16, .bold, tracking: -0.25).frame(minHeight: 21.6).accessibilityAddTraits(.isHeader)
                if let detail { Text(detail).fleetLine().foregroundStyle(Look.muted) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let close { IconButton("Close", "xmark", size: 13, action: close).keyboardShortcut(.cancelAction) }
        }
        .padding(EdgeInsets(top: 15, leading: 18, bottom: 11, trailing: 18))
    }
}

struct FleetSheetFooter<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        HStack(spacing: 8) { content }.padding(.horizontal, 18).padding(.vertical, 11).topEdge()
    }
}

extension View {
    /// `.sm`, with the mock-up's line height.
    func fleetSmall() -> some View { font(.system(size: 11.5)).lineSpacing(1.5).frame(minHeight: 15.5) }
    /// Body text at the mock-up's line height, on one line or several.
    func fleetLine(_ size: CGFloat = 13) -> some View { font(.system(size: size)).lineSpacing(size * 0.16).frame(minHeight: (size * 1.35).rounded(.up) - 0.4) }
}

/// What a wide view says when it has nothing to show.
struct FleetEmpty<Actions: View>: View {
    let symbol: String
    let title: String
    let detail: String
    @ViewBuilder var actions: Actions
    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 26)).foregroundStyle(Look.muted)
            Text(title).type(14, .bold).padding(.top, 4)
            Text(detail).foregroundStyle(Look.muted).multilineTextAlignment(.center).frame(maxWidth: 380)
            HStack(spacing: 8) { actions }.padding(.top, 8)
        }
        .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor func fleetCopy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

/// Copies, then says so on itself.
struct FleetCopyButton: View {
    let title: String
    let text: () -> String
    var small = true
    @State private var copied = false
    init(_ title: String, small: Bool = true, text: @autoclosure @escaping () -> String) { self.title = title; self.small = small; self.text = text }
    var body: some View {
        Button { fleetCopy(text()); copied = true } label: {
            if copied { Image(systemName: "checkmark").font(.system(size: 10.5, weight: .semibold)); Text("Copied") } else { Text(title) }
        }
        .buttonStyle(.mac(small: small))
        .task(id: copied) { if copied { try? await Task.sleep(for: .seconds(1.8)); copied = false } }
    }
}

struct FleetSMTP: Equatable {
    let host: String
    let port: Int

    /// Reads "127.0.0.1:1025" and "[::1]:1025".
    init?(_ address: String?) {
        guard let address, let colon = address.lastIndex(of: ":"), let port = Int(address[address.index(after: colon)...]), 1...65_535 ~= port else { return nil }
        host = address[..<colon].trimmingCharacters(in: .init(charactersIn: "[]"))
        self.port = port
        guard !host.isEmpty else { return nil }
    }
    init(host: String, port: Int) { self.host = host; self.port = port }

    /// The same names `mcatch run` gives a test.
    var text: String { "SMTP_HOST=\(host)\nSMTP_PORT=\(port)\nSMTP_URL=smtp://\(host.contains(":") ? "[\(host)]" : host):\(port)\n" }
}
#endif
