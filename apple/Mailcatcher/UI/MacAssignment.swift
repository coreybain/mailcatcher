#if os(macOS)
import SwiftUI
import UniformTypeIdentifiers

// Only this window can resolve a drag. No mail content or credentials leave
// the process, including when a user drops onto a different application.
struct MailDrag: Codable, Transferable {
    let source: UUID
    let ids: Set<String>

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "com.spiritdevs.Mailcatcher.mail-selection"))
            .visibility(.ownProcess)
    }
}

struct MailDragPreview: View {
    let message: Message
    let count: Int
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: count > 1 ? "envelope.stack" : "envelope").font(.title2).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(count == 1 ? message.title : "\(count) selected emails").fontWeight(.semibold)
                Text(count == 1 ? message.projectSender ?? message.from : "Drop on a project")
                    .font(.callout).foregroundStyle(.secondary)
            }.lineLimit(1)
        }
        .padding(10).frame(maxWidth: 285, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: 12))
    }
}

struct AssignmentReceipt {
    let client: Client
    let undo: String
    let summary: String
    let future: Bool
}

extension ProjectCommands {
    func prepareAssignment(_ name: String, ids: Set<String>, quick: Bool, fromMenu: Bool = false, mailbox: Mailbox) {
        guard !ids.isEmpty else { return }
        assignment = nil
        perform("Checking matches…", preserveUndo: true) {
            let draft = try await mailbox.previewAssignment(name: name, ids: Array(ids), selectedOnly: quick && ids.count == 1)
            if quick, ids.count == 1, let choice = draft.preview.choices?.first, choice.ids.count == 1 {
                try await self.assign(draft, choice: choice, future: false, mailbox: mailbox)
            } else if fromMenu {
                self.menuAssignment = draft
            } else {
                self.assignment = draft
            }
        }
    }

    func confirm(_ draft: AssignmentDraft, choice: AssignmentChoice, future: Bool, mailbox: Mailbox) {
        assignment = nil
        menuAssignment = nil
        perform("Assigning mail…") {
            try await self.assign(draft, choice: choice, future: future, mailbox: mailbox)
        }
    }

    private func assign(_ draft: AssignmentDraft, choice: AssignmentChoice, future: Bool, mailbox: Mailbox) async throws {
        let request = draft.applying(choice, future: future)
        guard let token = try await mailbox.applyAssignment(request, client: draft.client) else {
            throw ClientError("Refresh the inbox to check this assignment.")
        }
        undo = nil
        undoRead = []
        let project = mailbox.projectTitle(request.name)
        let summary = choice.ids.isEmpty ? "Rule saved for \(project)" : "\(mailCount(choice.ids.count)) moved to \(project)"
        receipt = AssignmentReceipt(client: draft.client, undo: token, summary: summary, future: request.future)
    }

    func undoAssignment(_ receipt: AssignmentReceipt, mailbox: Mailbox) {
        perform("Restoring assignments…", preserveUndo: true) {
            try await mailbox.applyAssignment(AssignmentRequest(undo: receipt.undo), client: receipt.client)
            self.receipt = nil
            self.feedback = "Assignment undone."
        }
    }
}

private func mailCount(_ count: Int) -> String {
    count == 1 ? "1 email" : "\(count) emails"
}

struct AssignmentPopover: View {
    @Environment(Mailbox.self) private var mailbox
    let commands: ProjectCommands
    let draft: AssignmentDraft
    @State private var scope: AssignmentScope = .selected
    @State private var future = false
    @State private var reviewing = false
    private var choices: [AssignmentChoice] { draft.preview.choices ?? [] }
    private var name: String { draft.request.name }
    private var total: Int { draft.request.ids.count }

    var body: some View {
        if let choice = choices.first(where: { $0.scope == scope }) {
            let count = choice.ids.count
            let matches = draft.matches(choice)
            VStack(alignment: .leading, spacing: 14) {
                AssignmentHeader(name: name, detail: total == 1 ? "From \(draft.sender)" : "\(total) selected emails",
                                 review: reviewing ? mailCount(count) : nil)
                if reviewing {
                    AssignmentReview(messages: matches)
                } else {
                    VStack(spacing: 0) {
                        ForEach(choices) { option in
                            AssignmentRow(option: option, total: total, subject: draft.subject, selected: option.scope == scope) {
                                scope = option.scope
                                if !option.allowsRule { future = false }
                            }
                        }
                    }.background(.quaternary.opacity(0.55), in: .rect(cornerRadius: 11))
                }
                VStack(alignment: .leading, spacing: 5) {
                    Toggle(isOn: choice.existing == true ? .constant(true) : $future) {
                        Text("Automatically assign future matches").frame(maxWidth: .infinity, alignment: .leading)
                    }
                        .toggleStyle(.switch).controlSize(.small)
                        .disabled(!choice.allowsRule)
                    AssignmentNote(choice: choice, matches: matches, notice: draft.preview.notice, future: future)
                }
                Divider()
                HStack(spacing: 9) {
                    Button {
                        reviewing.toggle()
                    } label: {
                        HStack(spacing: 3) {
                            Text(reviewing ? "Back" : "Review \(mailCount(count))")
                            if !reviewing { Image(systemName: "chevron.right").font(.caption.bold()) }
                        }
                    }.buttonStyle(.link).disabled(count == 0)
                    Spacer(minLength: 0)
                    Button("Cancel") { commands.assignment = nil; commands.menuAssignment = nil }.keyboardShortcut(.cancelAction)
                    Button(count == 0 ? "Save Rule" : "Assign \(mailCount(count))") {
                        commands.confirm(draft, choice: choice, future: future, mailbox: mailbox)
                    }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                        .disabled(commands.busy || count == 0 && !future)
                }
            }
            .controlSize(.regular).font(.body).padding(17).frame(width: 428)
        }
    }
}

private struct AssignmentHeader: View {
    @Environment(Mailbox.self) private var mailbox
    let name: String
    let detail: String
    let review: String?
    var body: some View {
        let project = mailbox.projectTitle(name)
        let options = mailbox.projectOptions?[name]
        HStack(spacing: 11) {
            ProjectIcon(name: name, options: options, size: 40).font(.title)
                .frame(width: 40, height: 40)
                .background((options?.tint ?? .accentColor).opacity(0.12), in: .rect(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 2) {
                Text(review.map { "\($0) for \(project)" } ?? "Assign to \(project)")
                    .font(.title2.bold()).lineLimit(1).help(project)
                Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
        }
    }
}

private struct AssignmentRow: View {
    let option: AssignmentChoice
    let total: Int
    let subject: String
    let selected: Bool
    let choose: () -> Void

    private var content: (String, String, String) {
        switch option.scope {
        case .selected: ("envelope", total == 1 ? "Just this email" : "Selected emails", total == 1 ? subject : "\(total) selected")
        case .sender: ("at", "This email address", option.value)
        case .domain: ("globe", "This domain", "@" + option.value)
        case .provider: ("point.3.connected.trianglepath.dotted", "This provider", "\(option.value) and its subdomains")
        }
    }

    var body: some View {
        let (symbol, title, detail) = content
        Button(action: choose) {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.title3).frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).fontWeight(.semibold).foregroundStyle(.primary)
                    Text(detail).foregroundStyle(.secondary).font(.callout).truncationMode(.middle).help(detail)
                }.foregroundStyle(Color.primary).lineLimit(1)
                Spacer(minLength: 0)
                Text(mailCount(option.ids.count)).font(.callout).monospacedDigit().fixedSize()
                Image(systemName: selected ? "largecircle.fill.circle" : "circle").font(.title3)
            }
            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
            .padding(.horizontal, 12).frame(height: 55).contentShape(Rectangle())
            .background(Color.accentColor.opacity(selected ? 0.10 : 0), in: .rect(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).stroke(Color.accentColor.opacity(selected ? 0.4 : 0)) }
        }
        .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct AssignmentNote: View {
    @Environment(Mailbox.self) private var mailbox
    let choice: AssignmentChoice
    let matches: [AssignmentMessage]
    let notice: String?
    let future: Bool

    var body: some View {
        let others = Set(matches.map(\.project)).subtracting(["Unsorted"]).sorted()
        VStack(alignment: .leading, spacing: 3) {
            if let conflict = choice.conflict {
                Text("A rule in \(mailbox.projectTitle(conflict)) overlaps. You can move existing mail here or edit that rule first.")
                    .foregroundStyle(.orange)
            } else if choice.existing == true {
                Text("This rule already applies to future mail.")
            } else if choice.scope == .selected {
                Text(notice ?? (choice.ids.isEmpty ? "Already assigned. Choose a broader match to create a rule." :
                    "Choose an address, domain or provider to set up a rule."))
            } else if choice.scope == .provider {
                let domains = Set(matches.compactMap { $0.sender.split(separator: "@").last.map(String.init) }).sorted()
                Text(domains.isEmpty ? "Includes all subdomains." : "Matches \(domains.joined(separator: ", ")).")
                    .lineLimit(2).help(domains.joined(separator: ", "))
            } else {
                Text(future ? "Manage this rule in Project Settings → Rules." : "Only existing emails will move.")
            }
            if !others.isEmpty {
                Text("Moves mail from \(others.map(mailbox.projectTitle).joined(separator: ", ")).")
                    .foregroundStyle(.orange).lineLimit(2)
            }
        }.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

private struct AssignmentReview: View {
    @Environment(Mailbox.self) private var mailbox
    let messages: [AssignmentMessage]
    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(messages) { message in
                    HStack(spacing: 10) {
                        Image(systemName: "envelope").foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(message.subject.isEmpty ? "No subject" : message.subject).fontWeight(.medium)
                            Text(message.sender).font(.callout).foregroundStyle(.secondary)
                        }.lineLimit(1)
                        Spacer()
                        Text(mailbox.projectTitle(message.project)).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }.padding(.horizontal, 12).frame(height: 50)
                    Divider().padding(.leading, 40)
                }
            }
        }.frame(height: min(220, CGFloat(messages.count) * 51))
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 11))
    }
}
#endif
