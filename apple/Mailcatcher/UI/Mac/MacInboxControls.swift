#if os(macOS)
import SwiftUI

/// `select.sel`: a real menu behind the mock-up's compact control.
struct InboxSelect: View {
    struct Option: Identifiable, Equatable {
        let value: String
        let label: String
        var id: String { value }
        init(_ value: String, _ label: String? = nil) { self.value = value; self.label = label ?? value }
    }
    let title: String
    let options: [Option]
    @Binding var selection: String
    var fill = true
    var color = Look.ink

    var body: some View {
        Menu {
            Picker(title, selection: $selection) { ForEach(options) { Text($0.label).tag($0.value) } }
                .pickerStyle(.inline).labelsHidden()
        } label: {
            HStack(spacing: 6) {
                Text(options.first { $0.value == selection }?.label ?? selection).lineLimit(1)
                if fill { Spacer(minLength: 0) }
                Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .bold))
            }
            .font(.system(size: 12)).foregroundStyle(color)
            .padding(.leading, 9).padding(.trailing, 7).frame(maxWidth: fill ? .infinity : nil).frame(height: 24)
            .background { RoundedRectangle(cornerRadius: 6).fill(Look.button).shadow(color: .black.opacity(0.11), radius: 0.75, y: 1) }
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Look.buttonEdge, lineWidth: 0.5) }
            .contentShape(.rect(cornerRadius: 6))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .fixedSize(horizontal: !fill, vertical: true)
        .accessibilityLabel(title).accessibilityValue(options.first { $0.value == selection }?.label ?? selection)
    }
}

/// `.sw`: the mock-up's switch. The system one turns grey in a background window.
struct InboxSwitch: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 10) {
            configuration.label
            Button { configuration.isOn.toggle() } label: {
                Capsule().fill(configuration.isOn ? Look.accent : Look.wash2).frame(width: 30, height: 18)
                    .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                        Circle().fill(.white).shadow(color: .black.opacity(0.27), radius: 1.5, y: 1).frame(width: 14, height: 14).padding(2)
                    }
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain).calm(.easeInOut(duration: 0.18), value: configuration.isOn)
        }
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

/// Lays chips out like words, starting a new line when one doesn't fit.
struct Wrap: Layout {
    var spacing: CGFloat = 6

    private func rows(_ width: CGFloat, _ subviews: Subviews) -> [(range: Range<Int>, height: CGFloat)] {
        var rows = [(range: Range<Int>, height: CGFloat)](), start = 0, x: CGFloat = 0, height: CGFloat = 0
        for (index, view) in subviews.enumerated() {
            let size = view.sizeThatFits(.unspecified)
            if index > start, x + size.width > width {
                rows.append((start..<index, height))
                start = index; x = 0; height = 0
            }
            x += size.width + spacing; height = max(height, size.height)
        }
        if start < subviews.count { rows.append((start..<subviews.count, height)) }
        return rows
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity, rows = rows(width, subviews)
        let height = rows.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: width.isFinite ? width : subviews.reduce(0) { $0 + $1.sizeThatFits(.unspecified).width + spacing }, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(bounds.width, subviews) {
            var x = bounds.minX
            for index in row.range {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: .unspecified)
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }
}

/// A borderless field that hands arrows, Return, Tab and Escape to its owner
/// before the text system uses them, and shows dots in Privacy Mode.
struct InboxField: View {
    let label: String
    let prompt: String
    @Binding var text: String
    var size: CGFloat = 13
    @Binding var focus: Bool
    var command: (Selector) -> Bool = { _ in false }
    @Environment(MacState.self) private var state

    var body: some View {
        // A secure field is a different control, so the swap needs a new one.
        Field(label: label, prompt: prompt, text: $text, size: size, secure: state.privacy, focus: $focus, command: command)
            .id(state.privacy).frame(height: ceil(size * 1.2)).padding(.bottom, 1)
    }

    private struct Field: NSViewRepresentable {
        let label: String
        let prompt: String
        @Binding var text: String
        let size: CGFloat
        let secure: Bool
        @Binding var focus: Bool
        let command: (Selector) -> Bool

        func makeCoordinator() -> Coordinator { Coordinator(self) }

        func makeNSView(context: Context) -> NSTextField {
            let field = secure ? NSSecureTextField() : NSTextField()
            field.isBordered = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.lineBreakMode = .byTruncatingTail
            field.cell?.isScrollable = true
            field.cell?.wraps = false
            field.font = .systemFont(ofSize: size)
            field.textColor = NSColor(Look.ink)
            field.delegate = context.coordinator
            field.setContentHuggingPriority(.defaultLow, for: .horizontal)
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return field
        }

        func updateNSView(_ field: NSTextField, context: Context) {
            context.coordinator.owner = self
            if field.stringValue != text { field.stringValue = text }
            field.placeholderAttributedString = NSAttributedString(string: prompt, attributes: [.foregroundColor: NSColor(Look.hint), .font: NSFont.systemFont(ofSize: size)])
            field.setAccessibilityLabel(label)
            guard focus else { return }
            // The field may not be in its window yet on the first update.
            DispatchQueue.main.async {
                guard let window = field.window else { return }
                if field.currentEditor() == nil { window.makeFirstResponder(field) }
                field.currentEditor()?.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0)
                focus = false
            }
        }

        @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
            var owner: Field
            init(_ owner: Field) { self.owner = owner }
            func controlTextDidChange(_ notification: Notification) {
                if let field = notification.object as? NSTextField, owner.text != field.stringValue { owner.text = field.stringValue }
            }
            func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool { owner.command(selector) }
        }
    }
}

/// A project's own picture or symbol. Unsorted keeps its tray.
struct InboxProjectIcon: View {
    @Environment(Mailbox.self) private var mailbox
    let project: String
    var size: CGFloat = 16
    /// One colour for symbols. A logo keeps its own.
    var tint: Color?
    var body: some View {
        let options = mailbox.projectOptions?[project]
        Group {
            if project == "Unsorted", options?.icon.isEmpty != false, options?.logo == nil {
                Image(systemName: "tray").foregroundStyle(tint ?? Look.dynamic(0xD9780F, 0xD9780F))
            } else if let options, options.logo == nil, !options.icon.isEmpty {
                // Some symbols are twice as wide as others.
                Image(systemName: options.icon).resizable().scaledToFit().padding(size * 0.03).foregroundStyle(tint ?? options.tint ?? Look.muted)
            } else { ProjectIcon(name: project, options: options, size: size) }
        }
        .font(.system(size: size * 0.75)).frame(width: size, height: size).accessibilityHidden(true)
    }
}

/// Where an email came from, in its colour. A `Text`, so it can sit in a line.
enum EnvironmentText {
    @MainActor static func text(_ environment: MailEnvironment, _ inbox: InboxActions) -> Text {
        guard inbox.state.environmentColors else { return Text(environment.short) }
        return Text(environment.short).fontWeight(.semibold).foregroundStyle(Look.label(inbox.data.colorCode(of: environment.name)))
    }
}

extension Look {
    /// A label colour for both appearances, lightened in dark mode like `.pill`.
    static func label(_ code: String) -> Color {
        guard let color = hex(code) else { return muted }
        return Color(nsColor: NSColor(name: nil) { appearance in
            NSColor(tinted(color, dark: appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua))
        })
    }
}
#endif
