import SwiftUI

struct ProjectEditor: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(\.dismiss) private var dismiss
    let sender: String?
    let saved: (String?) -> Void
    @State private var project: String
    @State private var name = ""
    @State private var addresses: [String]
    @State private var previous: [String]?
    @State private var input = ""
    @State private var saving = false
    @State private var removing = false
    @State private var error: String?
    @FocusState private var naming: Bool

    init(mailbox: Mailbox, project: String = "", sender: String? = nil, saved: @escaping (String?) -> Void = { _ in }) {
        self.sender = sender
        self.saved = saved
        let current = mailbox.projectRules?[project]
        _project = State(initialValue: project)
        _previous = State(initialValue: current)
        _addresses = State(initialValue: current ?? sender.map { [$0] } ?? [])
    }

    private var target: String {
        project.isEmpty ? name.trimmingCharacters(in: .whitespacesAndNewlines) : project
    }

    private var suggestions: [String] {
        var seen = Set(addresses)
        var recent = [String]()
        for message in mailbox.messages where message.project == "Unsorted" {
            if let address = message.projectSender, seen.insert(address).inserted { recent.append(address) }
            if recent.count == 6 { break }
        }
        return recent
    }

    private var destinations: [String] { mailbox.projects.filter { $0 != "Unsorted" } }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if sender != nil {
                        Picker("Project", selection: $project) {
                            Text("New project").tag("")
                            ForEach(destinations, id: \.self) { Text($0).tag($0) }
                        }
                        .onChange(of: project) {
                            previous = mailbox.projectRules?[project]
                            addresses = previous ?? []
                            if let sender, !addresses.contains(sender) { addresses.append(sender) }
                            error = nil
                        }
                    }
                    if project.isEmpty {
                        TextField("Project name", text: $name).focused($naming).autocorrectionDisabled()
                    } else if sender == nil {
                        Label { Text(project) } icon: { ProjectIcon(name: project) }
                    }
                } footer: {
                    if mailbox.projectRules == nil {
                        Text("Connect to an updated Mailcatcher listener or relay to manage projects.")
                    } else if mailbox.relay != nil {
                        Text("Everyone on this relay shares these projects.")
                    }
                }
                Section {
                    HStack {
                        TextField("Sender email address", text: $input)
                            .autocorrectionDisabled().onSubmit(add)
                            #if os(iOS)
                            .keyboardType(.emailAddress).textInputAutocapitalization(.never)
                            #endif
                        Button("Add", action: add).buttonStyle(.borderless).disabled(input.isEmpty)
                    }
                    ForEach(addresses, id: \.self) { address in
                        HStack {
                            Text(address).textSelection(.enabled)
                            Spacer()
                            Button("Remove \(address)", systemImage: "minus.circle") { addresses.removeAll { $0 == address } }
                                .buttonStyle(.borderless).labelStyle(.iconOnly)
                        }
                    }
                } header: {
                    Text("Senders")
                } footer: {
                    Text("Mailcatcher sorts existing and future mail from these addresses. Test runs and project headers take priority.")
                }
                if let error { Text(error).foregroundStyle(.red) }
                if !suggestions.isEmpty {
                    Section("Recent unsorted senders") {
                        ForEach(suggestions, id: \.self) { address in
                            Button { addresses.append(address) } label: {
                                Label(address, systemImage: "plus.circle")
                            }.buttonStyle(.borderless)
                        }
                    }
                }
                if previous != nil && sender == nil {
                    Button("Remove project", role: .destructive) { removing = true }
                }
            }
            .formStyle(.grouped)
            .disabled(saving)
            .navigationTitle(sender != nil ? "Assign sender" : project.isEmpty ? "New project" : "Edit senders")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }.disabled(saving || target.isEmpty || mailbox.projectRules == nil)
                }
            }
            .onAppear { naming = project.isEmpty && sender == nil }
            .confirmationDialog("Remove \(target) and its settings?", isPresented: $removing, titleVisibility: .visible) {
                Button("Remove project", role: .destructive) { save(remove: true) }
            } message: {
                Text("This removes all project settings and rules\(mailbox.relay == nil ? "" : " for everyone on this relay"). Mail stays in the inbox. Messages with a project header or test run keep the project name.")
            }
        }
        .interactiveDismissDisabled(saving)
        #if os(macOS)
        .frame(width: 470, height: 480)
        #endif
    }

    private func add() {
        for entry in input.split(separator: ",") {
            let address = entry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !address.isEmpty && !addresses.contains(address) { addresses.append(address) }
        }
        input = ""
        error = nil
    }

    private func save(remove: Bool = false) {
        add()
        if project.isEmpty && mailbox.projectRules?[target] != nil {
            error = "That project already exists. Choose Edit Senders for that project."
            return
        }
        saving = true
        Task {
            do {
                try await mailbox.saveProject(name: target, senders: remove ? [] : addresses, previous: previous, remove: remove)
                saved(remove ? nil : target)
                dismiss()
            } catch {
                self.error = error.localizedDescription
                saving = false
            }
        }
    }
}

#if os(macOS)
struct ProjectSettings: View {
    @Environment(Mailbox.self) private var mailbox
    @State private var editing: String?
    @State private var suggestion: String?

    var body: some View {
        let projects = mailbox.projects.filter { $0 != "Unsorted" }
        let suggestions = ProjectMatcher.suggestions(in: mailbox.messages)
        Form {
            Section {
                HStack {
                    Text(projects.isEmpty ? "No projects yet" : "Projects")
                    Spacer()
                    Button("New Project", systemImage: "plus") { suggestion = nil; editing = "" }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                        .help("New project")
                        .disabled(mailbox.projectRules == nil)
                }
                ForEach(projects, id: \.self) { project in
                    HStack {
                        let options = mailbox.projectOptions?[project]
                        ProjectIcon(name: project, options: options)
                        Text(mailbox.projectTitle(project)).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if options?.archived == true { Text("Archived").foregroundStyle(.secondary) }
                        else {
                            let count = mailbox.projectRules?[project]?.count ?? 0
                            Text(count == 1 ? "1 sender" : "\(count) senders").foregroundStyle(.secondary)
                        }
                        Button(mailbox.projectOptions == nil ? "Edit Senders…" : "Settings…") {
                            suggestion = nil
                            editing = project
                        }
                        .disabled(mailbox.projectRules == nil)
                        .accessibilityLabel("Settings for \(project)")
                    }
                }
            } footer: {
                if mailbox.projectRules == nil {
                    Text("Connect to an updated Mailcatcher listener or relay to manage projects.")
                } else if mailbox.projectOptions == nil {
                    Text("This service supports sender rules. Update it to customise projects and manage saved examples.")
                } else {
                    Text("Use + to create a project. Archived projects stay here so you can bring them back.")
                }
            }
            if !mailbox.trashedIDs.isEmpty {
                ProjectTrashSection(projects: mailbox.projects)
            }
            if mailbox.projectOptions != nil && !suggestions.isEmpty {
                Section("Suggested from unsorted mail") {
                    ForEach(suggestions, id: \.domain) { match in
                        HStack {
                            Text(match.domain).lineLimit(1)
                            Spacer()
                            Text("\(match.count) messages").foregroundStyle(.secondary)
                            Button("Create Project…") { suggestion = match.domain; editing = "" }
                        }
                    }
                }
            }
        }
        .sheet(isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
            MacProjectEditor(mailbox: mailbox, project: editing ?? "", tab: .appearance, suggestedDomain: suggestion) { _ in }
        }
    }
}
#endif
