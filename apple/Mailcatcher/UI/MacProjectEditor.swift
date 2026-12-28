#if os(macOS)
import SwiftUI

enum ProjectTab: String, CaseIterable, Identifiable {
    case appearance, rules, notifications, testing, storage

    var id: Self { self }
    var title: String { rawValue.capitalized }
    var symbol: String {
        switch self {
        case .appearance: "paintpalette"
        case .rules: "line.3.horizontal.decrease.circle"
        case .notifications: "bell"
        case .testing: "checkmark.seal"
        case .storage: "internaldrive"
        }
    }
    var shortcut: KeyEquivalent {
        switch self {
        case .appearance: "1"
        case .rules: "2"
        case .notifications: "3"
        case .testing: "4"
        case .storage: "5"
        }
    }
}

struct MacProjectEditor: View {
    @Environment(\.dismiss) private var dismiss
    private let saved: (String?) -> Void
    @State private var draft: ProjectDraft
    @State private var tab: ProjectTab
    @State private var discarding = false
    @State private var deleting = false
    @State private var aging = 0
    @State private var confirmingAge = false
    @FocusState private var focus: ProjectField?

    init(mailbox: Mailbox, project: String, tab: ProjectTab = .appearance, suggestedDomain: String? = nil,
         saved: @escaping (String?) -> Void = { _ in }) {
        self.saved = saved
        _draft = State(initialValue: ProjectDraft(mailbox: mailbox, project: project, suggestedDomain: suggestedDomain))
        _tab = State(initialValue: tab)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let conflict = draft.conflict, conflict != .changed || draft.edited {
                ProjectConflictBanner(draft: draft, conflict: conflict)
                Divider()
            }
            page
                .formStyle(.grouped)
                .toggleStyle(.switch)
                .disabled(draft.saving || !draft.supportsRules)
                .frame(maxHeight: .infinity)
            Divider()
            footer
        }
        .frame(minWidth: 560, idealWidth: 580, maxWidth: 760, minHeight: 440, idealHeight: 690, maxHeight: 820)
        .interactiveDismissDisabled(draft.saving || draft.edited)
        .onAppear { if draft.isNew && tab == .appearance { focus = .name } }
        .onChange(of: draft.conflict, initial: true) {
            // With nothing to lose, show the latest settings without asking.
            if draft.conflict == .changed && !draft.edited { draft.merge() }
        }
        .confirmationDialog("Discard your changes?", isPresented: $discarding) {
            Button("Discard Changes", role: .destructive) { dismiss() }
            Button("Keep Editing", role: .cancel) {}
        } message: {
            Text(draft.isNew ? "Mailcatcher hasn’t created this project yet." : "\(draft.title) will keep its saved settings.")
        }
        .confirmationDialog("Keep less mail in \(draft.title)?", isPresented: $confirmingAge) {
            Button("Save and Hide Mail", role: .destructive) { save() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(aging == 1 ? "1 loaded message is" : "\(aging) loaded messages are") past this project’s limit. Mailcatcher will hide older mail from the inbox. Saved examples stay.")
        }
        .confirmationDialog("Delete \(draft.title)?", isPresented: $deleting) {
            Button("Delete Project", role: .destructive) { save(remove: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the project’s settings and rules\(draft.mailbox.relay == nil ? "" : " for everyone on this relay"). It doesn’t delete mail. Messages with a project header or test run still appear under \(draft.target).")
        }
    }

    private var header: some View {
        VStack(spacing: 10) {
            HStack(spacing: 7) {
                ProjectIcon(name: draft.target, options: draft.options)
                Text(draft.title).lineLimit(1).truncationMode(.middle)
            }
            .font(.headline)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            HStack(spacing: 4) {
                ForEach(ProjectTab.allCases) { item in
                    ProjectTabButton(tab: item, selected: tab == item) { tab = item }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Project settings")
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 8)
    }

    @ViewBuilder private var page: some View {
        switch tab {
        case .appearance: ProjectAppearancePage(draft: draft, focus: $focus)
        case .rules: ProjectRulesPage(draft: draft, focus: $focus)
        case .notifications: ProjectNotificationsPage(draft: draft)
        case .testing: ProjectTestingPage(draft: draft)
        case .storage: ProjectStoragePage(draft: draft) { deleting = true }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            status
            Spacer(minLength: 0)
            if draft.saving { ProgressView().controlSize(.small).accessibilityLabel("Saving") }
            Button("Cancel") {
                if draft.edited { discarding = true } else { dismiss() }
            }
            .keyboardShortcut(.cancelAction)
            .disabled(draft.saving)
            Button(draft.isNew ? "Create Project" : "Save") { submit() }
                // Return adds the typed rule. Elsewhere it saves the project.
                .keyboardShortcut(focus?.isRule == true ? nil : .defaultAction)
                .disabled(draft.saving || !draft.supportsRules || draft.problem != nil || draft.conflict != nil || !(draft.edited || draft.isNew))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    @ViewBuilder private var status: some View {
        if let error = draft.error {
            Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        } else if !draft.supportsRules {
            Text("Connect to an updated Mailcatcher listener or relay to manage projects.").foregroundStyle(.secondary)
        } else if let problem = draft.problem {
            HStack(spacing: 6) {
                Text(problem.message).foregroundStyle(.secondary)
                if problem.tab != tab {
                    Button("Show") {
                        tab = problem.tab
                        if draft.isNew && problem.tab == .appearance { focus = .name }
                    }
                    .buttonStyle(.link)
                    .accessibilityLabel("Show in \(problem.tab.title)")
                }
            }
        } else if tab == .notifications {
            Text("Applies only to this Mac").foregroundStyle(.secondary)
        } else if draft.mailbox.relay != nil {
            Label("Shared with everyone on this relay", systemImage: "person.2").foregroundStyle(.secondary)
                .help("Settings marked for this Mac stay on this Mac.")
        }
    }

    private func submit() {
        guard draft.commitEntries() else {
            tab = .rules
            return
        }
        guard draft.problem == nil, draft.conflict == nil else { return }
        aging = draft.agingMessages
        if aging > 0 { confirmingAge = true } else { save() }
    }

    private func save(remove: Bool = false) {
        Task {
            guard await draft.save(remove: remove) else { return }
            saved(remove ? nil : draft.target)
            dismiss()
        }
    }
}

enum ProjectField: Hashable {
    case name, displayName, rule(ProjectRule)

    var isRule: Bool {
        if case .rule = self { true } else { false }
    }
}

private struct ProjectTabButton: View {
    let tab: ProjectTab
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: tab.symbol).font(.title2).frame(height: 22)
                Text(tab.title).font(.callout)
            }
            .frame(minWidth: 82)
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .foregroundStyle(selected ? Color.accentColor : .secondary)
            .background(Color.primary.opacity(selected ? 0.08 : hovering ? 0.04 : 0), in: .rect(cornerRadius: 8))
            .contentShape(.rect(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .keyboardShortcut(tab.shortcut, modifiers: .command)
        .accessibilityLabel(tab.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct ProjectConflictBanner: View {
    let draft: ProjectDraft
    let conflict: ProjectConflict

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.orange).accessibilityHidden(true)
            Text(message).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            switch conflict {
            case .connection:
                EmptyView()
            case .changed:
                Button("Use Latest") { draft.discardEdits() }
                    .help("Replace your edits with the project’s saved settings")
                Button("Merge") { draft.merge() }
                    .help("Keep the fields you edited and update the rest")
            case .removed:
                Button("Recreate") { draft.merge() }
                    .help("Keep your edits and create the project again when you save")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 9)
        .background(Color.orange.opacity(0.1))
    }

    private var message: String {
        switch conflict {
        case .connection: "The inbox connection changed. Close this editor and reopen the project."
        case .changed: "Someone changed this project while you were editing."
        case .removed: "Someone deleted this project while you had it open."
        }
    }
}
#endif
