#if os(macOS)
import SwiftUI

struct ProjectBatch: Identifiable {
    let id = UUID()
    let name: String
    let client: Client
    let ids: [String]
    var skipped = 0
}

@MainActor @Observable
final class ProjectCommands {
    private(set) var dragSource = UUID()
    var assignment: AssignmentDraft?
    var menuAssignment: AssignmentDraft?
    var receipt: AssignmentReceipt?
    func resetAssignments() {
        dragSource = UUID()
        assignment = nil
        menuAssignment = nil
        receipt = nil
    }

    var confirmation: ProjectBatch?
    var undo: ProjectBatch?
    var undoRead: [String] = []
    var error: String?
    var feedback: String?
    private(set) var busy = false
    private(set) var progress = ""

    func perform(_ label: String, preserveUndo: Bool = false, action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        progress = label
        feedback = nil
        if !preserveUndo { undo = nil; undoRead = []; receipt = nil }
        Task {
            defer { busy = false }
            do { try await action() }
            catch is CancellationError { self.error = "The inbox changed. Try again." }
            catch { self.error = error.localizedDescription }
        }
    }

    func prepareClear(_ name: String, mailbox: Mailbox) {
        perform("Checking messages…") {
            guard let client = mailbox.relay ?? mailbox.local else { throw ClientError("Connect to an inbox first.") }
            let ids = try await mailbox.projectAction(.preview, name: name)
            let skipped = mailbox.localOnlyCount(in: name, excluding: ids, clearing: true)
            guard !ids.isEmpty else {
                self.feedback = skipped == 0 ? "No messages to clear." : "No relay messages to clear. Skipped \(skipped) only on this Mac."
                return
            }
            self.confirmation = ProjectBatch(name: name, client: client, ids: ids, skipped: skipped)
        }
    }

    func apply(_ batch: ProjectBatch, mailbox: Mailbox, restore: Bool) {
        perform(restore ? "Restoring messages…" : "Moving to Trash…", preserveUndo: restore) {
            guard batch.client == (mailbox.relay ?? mailbox.local) else { throw CancellationError() }
            let ids = try await mailbox.projectAction(restore ? .restore : .trash, name: batch.name, ids: batch.ids)
            self.undo = restore || ids.isEmpty ? nil : ProjectBatch(name: batch.name, client: batch.client, ids: ids)
            self.feedback = restore ? "\(ids.count) restored." : "\(ids.count) moved to Trash."
        }
    }

    func markRead(_ name: String, mailbox: Mailbox) {
        perform("Marking as read…") {
            var ids = Set(mailbox.messages.filter { $0.project == name }.map(\.id))
            if mailbox.projectOptions != nil {
                ids.formUnion(try await mailbox.projectAction(.list, name: name))
            }
            self.undoRead = Array(ids.subtracting(mailbox.projectLibrary.readIDs))
            mailbox.projectLibrary.mark(self.undoRead, read: true)
            self.feedback = self.undoRead.isEmpty ? "All messages were already read." : "Marked \(self.undoRead.count) as read."
        }
    }

    func export(_ name: String, mailbox: Mailbox) {
        guard let client = mailbox.relay ?? mailbox.local else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Export"
        panel.message = "Choose a folder for the original emails in \(mailbox.projectTitle(name)). Each .eml file includes its attachments."
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        perform("Preparing export…") {
            guard client == (mailbox.relay ?? mailbox.local) else { throw CancellationError() }
            let ids = try await mailbox.projectAction(.list, name: name)
            let skipped = mailbox.localOnlyCount(in: name, excluding: ids, clearing: false)
            guard !ids.isEmpty else {
                throw ClientError(skipped == 0 ? "There are no messages to export." :
                    "No messages to export on the relay. Upload the \(skipped) on this Mac first.")
            }
            let destination = directory.appending(path: "Mailcatcher-" + UUID().uuidString.prefix(8), directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            do {
                for (i, id) in ids.enumerated() {
                    self.progress = "Exporting \(i + 1) of \(ids.count)…"
                    let message = try await client.message(id)
                    guard client == (mailbox.relay ?? mailbox.local), message.project == name, message.id == id else {
                        throw ClientError("The project changed during export. Please try again.")
                    }
                    let bytes = message.sourceBytes ?? Data(message.source.utf8)
                    try await Task.detached {
                        try bytes.write(to: destination.appending(path: String(format: "%06d.eml", i + 1)), options: .withoutOverwriting)
                    }.value
                }
            } catch {
                try? FileManager.default.removeItem(at: destination)
                throw error
            }
            NSWorkspace.shared.activateFileViewerSelecting([destination])
            self.feedback = "Exported \(ids.count) messages." + (skipped == 0 ? "" : " Skipped \(skipped) only on this Mac.")
        }
    }
}

struct ProjectActivity: View {
    @Environment(Mailbox.self) private var mailbox
    @Bindable var commands: ProjectCommands
    var body: some View {
        VStack(alignment: .leading) {
            if commands.busy {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(commands.progress)
                }
            } else if commands.feedback != nil || commands.undo != nil {
                HStack {
                    Text(commands.feedback ?? "Messages in Trash")
                    Spacer(minLength: 0)
                    if let batch = commands.undo {
                        Button("Undo") { commands.apply(batch, mailbox: mailbox, restore: true) }
                            .disabled(batch.client != (mailbox.relay ?? mailbox.local))
                    }
                    if !commands.undoRead.isEmpty {
                        Button("Undo") {
                            mailbox.projectLibrary.mark(commands.undoRead, read: false)
                            commands.undoRead = []
                            commands.feedback = nil
                        }
                    }
                    Button("Dismiss", systemImage: "xmark") {
                        commands.undoRead = []
                        commands.feedback = nil
                        commands.undo = nil
                    }.labelStyle(.iconOnly)
                }
            }
        }
        .font(.callout).buttonStyle(.borderless)
        .onChange(of: mailbox.relay ?? mailbox.local) {
            commands.feedback = nil
            commands.undo = nil
            commands.undoRead = []
            commands.confirmation = nil
            commands.resetAssignments()
        }
        .alert("Project action failed", isPresented: Binding(get: { commands.error != nil }, set: { if !$0 { commands.error = nil } })) {
            Button("OK") {}
        } message: { Text(commands.error ?? "") }
        .alert("Move \(commands.confirmation?.ids.count ?? 0) messages to Trash?",
               isPresented: Binding(get: { commands.confirmation != nil }, set: { if !$0 { commands.confirmation = nil } }),
               presenting: commands.confirmation) { batch in
            Button("Move to Trash", role: .destructive) { commands.apply(batch, mailbox: mailbox, restore: false) }
            Button("Cancel", role: .cancel) {}
        } message: { batch in
            let audience = mailbox.relay == nil ? "on this listener" : "for everyone on this relay"
            let skipped = batch.skipped == 0 ? "" : " Mail only on this Mac stays here (\(batch.skipped))."
            Text("This clears \(mailbox.projectTitle(batch.name)) \(audience), including messages outside your filters. Saved examples, rules and new arrivals stay.\(skipped) You can undo before the messages expire.")
        }
    }
}

struct ProjectTrashSection: View {
    @Environment(Mailbox.self) private var mailbox
    let projects: [String]
    @State private var selected = ""
    @State private var pending: ProjectBatch?
    @State private var busy = false
    @State private var notice: String?

    var body: some View {
        Section {
            Picker("Restore from", selection: $selected) {
                Text("All projects").tag("")
                ForEach(projects, id: \.self) { name in Text(mailbox.projectTitle(name)).tag(name) }
            }.disabled(busy)
            HStack {
                Text("\(mailbox.trashedIDs.count) in Trash across all projects").foregroundStyle(.secondary)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("Restore…") { check() }.disabled(busy)
            }
            if let notice { Text(notice).foregroundStyle(.secondary) }
        } header: {
            Text("Trash")
        } footer: {
            Text("Cleared messages and older mail stay here until the host deletes them. Restored mail skips project cleanup.")
        }
        .onChange(of: selected) { notice = nil }
        .alert("Restore \(pending?.ids.count ?? 0) messages?", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending
        ) { batch in
            Button("Restore") { restore(batch) }
            Button("Cancel", role: .cancel) {}
        } message: { batch in
            let scope = batch.name.isEmpty ? "all projects" : mailbox.projectTitle(batch.name)
            let audience = mailbox.relay == nil ? "on this listener" : "for everyone on this relay"
            Text("This brings back messages from \(scope) \(audience), including mail hidden by automatic cleanup.")
        }
    }

    private func check() {
        guard let client = mailbox.relay ?? mailbox.local else { return }
        let name = selected
        busy = true
        notice = nil
        Task {
            defer { busy = false }
            do {
                guard client == (mailbox.relay ?? mailbox.local) else { throw CancellationError() }
                let ids = name.isEmpty ? Array(mailbox.trashedIDs) : try await mailbox.projectAction(.hidden, name: name)
                guard !ids.isEmpty else { notice = "No messages to restore in this project."; return }
                pending = ProjectBatch(name: name, client: client, ids: ids)
            } catch { notice = error.localizedDescription }
        }
    }

    private func restore(_ batch: ProjectBatch) {
        busy = true
        Task {
            defer { busy = false }
            do {
                guard batch.client == (mailbox.relay ?? mailbox.local) else { throw CancellationError() }
                let ids = try await mailbox.projectAction(.restore, name: batch.name.isEmpty ? "Unsorted" : batch.name, ids: batch.ids)
                notice = "Restored \(ids.count) messages."
            } catch { notice = error.localizedDescription }
        }
    }
}
#endif
