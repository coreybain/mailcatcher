#if os(macOS)
import SwiftUI

/// A value Privacy Mode covers: an address, a code, a note. Press and hold
/// shows only that one. Use it for anything that came from an email.
struct Masked: View {
    @Environment(MacState.self) private var state
    @State private var peeking = false
    let text: String
    /// Off inside a button, where a press already means something else.
    var holds = true

    init(_ text: String, holds: Bool = true) { self.text = text; self.holds = holds }

    var body: some View {
        let covered = state.privacy && !peeking
        Text(text).opacity(covered ? 0 : 1)
            .background { if state.privacy { RoundedRectangle(cornerRadius: 4).fill(peeking ? Look.selection : Look.muted.opacity(0.62)) } }
            .calm(.easeInOut(duration: 0.2), value: covered)
            .modifier(PressAndHold(on: state.privacy && holds, pressed: $peeking))
            .accessibilityRepresentation {
                if covered { Text("Hidden").accessibilityAction(named: "Reveal") { peeking = true } } else { Text(text) }
            }
            .onChange(of: state.privacy) { peeking = false }
    }
}

/// A sentence with one private value in it, which can wrap like any text.
struct MaskedSentence: View {
    @Environment(MacState.self) private var state
    @State private var peeking = false
    let before: AttributedString
    let value: AttributedString
    let after: AttributedString

    var body: some View {
        let covered = state.privacy && !peeking
        Text(before + shown(covered) + after)
            .modifier(PressAndHold(on: state.privacy, pressed: $peeking))
            .accessibilityLabel(covered ? Text(before + AttributedString("a hidden address") + after) : Text(before + value + after))
            .onChange(of: state.privacy) { peeking = false }
    }

    private func shown(_ covered: Bool) -> AttributedString {
        guard covered else { return value }
        // Blocks as wide as the text, so the sentence keeps its shape.
        var hidden = value
        hidden.foregroundColor = .clear
        hidden.backgroundColor = Look.muted.opacity(0.62)
        return hidden
    }
}

private struct PressAndHold: ViewModifier {
    let on: Bool
    @Binding var pressed: Bool
    func body(content: Content) -> some View {
        if on {
            content.contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 0).onChanged { _ in pressed = true }.onEnded { _ in pressed = false })
                .help("Press and hold to reveal")
        } else { content }
    }
}

/// `.hid`: stands in for content Privacy Mode covers completely.
struct HiddenContent: View {
    @Environment(MacState.self) private var state
    let what: String
    init(_ what: String) { self.what = what }
    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "eye.slash").font(.system(size: 22)).foregroundStyle(Look.muted)
            Text("\(what) hidden").type(14, .bold)
            Text("Privacy Mode is on.").foregroundStyle(Look.muted)
            Button("Turn Off Privacy Mode") { state.privacy = false }.buttonStyle(.mac(small: true)).padding(.top, 6)
        }
        .padding(20).frame(maxWidth: .infinity, minHeight: 230, maxHeight: .infinity)
    }
}

enum Privacy {
    /// A subject says what an email is about, so Privacy Mode shows its
    /// template instead. Never falls back to words from the email.
    static func subject(_ message: Message, hidden: Bool, template: String?, projects: [String]) -> String {
        guard hidden else { return message.title }
        if !message.template.isEmpty { return message.template }
        if let template, !template.isEmpty { return template }
        let sender = MailAddress.compact(message.from, fallback: "")
        // A sender's name can be a person. Only show one that is a project.
        let known = message.project == "Unsorted" ? projects.first { $0.localizedCaseInsensitiveCompare(sender) == .orderedSame } : projects.first
        return known.map { "Email from \($0)" } ?? "Email without a project"
    }
}
#endif
