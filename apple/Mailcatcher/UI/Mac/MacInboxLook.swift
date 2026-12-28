#if os(macOS)
import SwiftUI

/// In the Inbox: the row people see before they open the email.
struct MacInboxLook: View {
    @Environment(MacState.self) private var state
    let message: Message

    /// Subject lengths from typical column widths. Real apps vary.
    struct App: Identifiable {
        let name: String
        let subject: Int
        var id: String { name }
        static let all = [App(name: "Apple Mail on iPhone", subject: 34), App(name: "Gmail", subject: 60), App(name: "Outlook", subject: 38)]
    }

    static func cut(_ subject: String, at count: Int) -> (text: String, cut: Bool) {
        subject.count > count ? (String(subject.prefix(count)), true) : (subject, false)
    }

    /// The email's own preheader, or the first words a mail app would find.
    static func preview(_ message: Message, trial: String) -> (text: String, chosen: Bool) {
        if !trial.isEmpty { return (trial, true) }
        if let own = message.preheader { return (own.text, own.explicit) }
        let words = message.plainContent.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return (String(words.prefix(110)), false)
    }

    var body: some View {
        let trial = state.trials[message.id] ?? "", shown = Self.preview(message, trial: trial)
        ScrollView {
            VStack(alignment: .leading, spacing: 13) {
                RowBox {
                    HStack(spacing: 9) {
                        Image(systemName: shown.chosen ? "checkmark" : "exclamationmark.triangle").font(.system(size: 14))
                            .foregroundStyle(shown.chosen ? Look.green : Look.warn).frame(width: 16)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(trial.isEmpty ? (shown.chosen ? "Has a preheader" : "No preheader") : "Trying a preheader").bold().frame(height: 17.5)
                            Text(trial.isEmpty ? (shown.chosen ? "Mail apps show it after the subject." : "Mail apps will use the first words they find, including alt text.") : "This only changes the simulation.")
                                .type(11.5).foregroundStyle(Look.muted).frame(minHeight: 15.5)
                        }
                    }
                    TextField("Preheader", text: Binding { trial } set: { state.trials[message.id] = $0.isEmpty ? nil : String($0.prefix(400)) },
                              prompt: Text("Try one, for example the total and expiry date").foregroundStyle(Look.hint))
                        .labelsHidden().macField().accessibilityLabel("Try a preheader")
                }
                ForEach(App.all) { app in row(app, shown) }
                Text("Simulated from typical column widths. Real apps vary.").type(11.5).foregroundStyle(Look.muted)
            }
            .padding(16).frame(maxWidth: 560).frame(maxWidth: .infinity)
        }
        .background(Look.bar)
    }

    private func row(_ app: App, _ preview: (text: String, chosen: Bool)) -> some View {
        let subject = Self.cut(message.title, at: app.subject)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(app.name).frame(maxWidth: .infinity, alignment: .leading)
                Text(subject.cut ? "Subject cut at \(app.subject) characters" : "Whole subject fits")
            }
            .type(11.5, .semibold).foregroundStyle(Look.muted).frame(height: 15.5)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Text(MailAddress.compact(message.from, fallback: "No sender")).bold().frame(maxWidth: .infinity, alignment: .leading)
                    Text(message.capturedAt.formatted(.dateTime.hour(.defaultDigits(amPM: .omitted)).minute())).type(11.5).foregroundStyle(Look.muted)
                }
                .frame(height: 18)
                (Text(subject.text) + Text(subject.cut ? "…" : "").foregroundStyle(Look.muted))
                    .fontWeight(app.name == "Gmail" ? .semibold : app.name == "Outlook" ? .regular : .medium)
                    .foregroundStyle(app.name == "Outlook" ? Look.blue : Look.ink).frame(height: 18)
                Text(preview.text).type(12.5).foregroundStyle(preview.chosen ? Look.ink : Look.warn).frame(height: 18)
            }
            .type(13.5).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 13).padding(.vertical, 10)
            .background(Look.base, in: .rect(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).stroke(Look.edge, lineWidth: 1) }
            .frame(maxWidth: app.name.hasPrefix("Apple") ? 350 : .infinity)
        }
        .accessibilityElement(children: .combine)
    }
}
#endif
