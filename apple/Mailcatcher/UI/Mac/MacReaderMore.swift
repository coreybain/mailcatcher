#if os(macOS)
import SwiftUI

/// The More button. A narrow toolbar has no room for it, so the same items
/// move under Display.
struct ReaderMore: View {
    let message: Message
    let complete: Bool

    var body: some View {
        Menu { ReaderMoreItems(message: message, complete: complete) } label: {
            Image(systemName: "ellipsis.circle").font(.system(size: 14)).foregroundStyle(Look.muted).frame(width: 26, height: 26).contentShape(.rect)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().hoverWash(7).accessibilityLabel("More").help("More")
    }
}

/// Everything the reader could already do that the mock-up has no place for.
struct ReaderMoreItems: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacData.self) private var data
    @Environment(MacState.self) private var state
    @Inbox private var inbox
    let message: Message
    let complete: Bool

    @ViewBuilder var body: some View {
        let here = mailbox.messages.contains { $0.id == message.id }, saved = mailbox.savedIDs.contains(message.id)
        if here, mailbox.projectOptions != nil {
            Button(saved ? "Remove from Saved Examples" : "Save as Example") { inbox.saveExample(message, !saved) }
            Button("Compare with Saved Example…") { compareExample() }
        }
        if here, message.hasRun, !message.experiment.isEmpty { Button("Compare A/B…") { compareVariants() } }
        if here {
            Divider()
            Button("Edit Tags…") { state.pop = nil; state.tagging = message.id }
            if message.projectSender != nil {
                Button(message.project == "Unsorted" ? "Assign to Project…" : "Edit Senders…") { state.inbox.project = ProjectEdit(name: message.project == "Unsorted" ? "" : message.project, tab: .rules) }
            }
            if message.hasRun {
                Menu("Watch Run") {
                    Button("Warnings and Errors") { watch("warning") }
                    Button("Errors Only") { watch("error") }
                    if mailbox.watched[message.watchKey] != nil { Button("Stop Watching") { watch(nil) } }
                }
            }
        }
        Divider()
        Button("Delivery Details") { state.inspect(.details) }
        Button("Copy Message ID") { copy(message.id, "Message ID copied") }
        if complete {
            Button("Copy Source") { copy(message.source, "Source copied") }
            Divider()
            Button("Save Email…") { FileSaver.save(message.sourceBytes ?? Data(message.source.utf8), as: "message.eml", state) }
            if !message.files.isEmpty { Button("Save Attachments…") { FileSaver.save(message.files, state) } }
        }
    }

    private func copy(_ text: String, _ done: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        state.say(done)
    }

    private func watch(_ threshold: String?) {
        Task {
            do {
                try await mailbox.watch(message, threshold: threshold)
                state.say(threshold == nil ? "Stopped watching this run" : "You’ll get one alert for this run while Mailcatcher is open")
            } catch { state.say(error.localizedDescription) }
        }
    }

    private func compareVariants() {
        Task {
            do {
                let pair = try await mailbox.comparison(for: message)
                guard state.selection == message.id else { return }
                state.compare = CompareRequest(before: pair.a.id, after: pair.b.id, title: message.experiment, mode: .side)
            } catch { state.say(error.localizedDescription) }
        }
    }

    /// The newest example, of the same template when there is one.
    private func compareExample() {
        Task {
            do {
                let saved = mailbox.savedIDs, ids = try await mailbox.projectAction(.list, name: message.project).filter { $0 != message.id && saved.contains($0) }.sorted(by: >)
                let alike = ids.first { id in mailbox.messages.first { $0.id == id }.map { $0.template == message.template && (!message.template.isEmpty || $0.layout == message.layout) } == true }
                guard let example = alike ?? ids.first else { return state.say("Save another email in this project as an example first") }
                guard state.selection == message.id else { return }
                let template = data.template(for: message)
                state.compare = CompareRequest(before: example, after: message.id, title: template?.suggested == false ? template?.name ?? "" : inbox.subject(message), template: template?.id)
            } catch { state.say(error.localizedDescription) }
        }
    }
}
#endif
