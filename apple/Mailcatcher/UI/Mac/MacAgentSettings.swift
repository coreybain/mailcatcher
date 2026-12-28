#if os(macOS)
import SwiftUI

/// Settings, Agents. One row for each place a fix request can go, then Ask.
struct MacAgentSettings: View {
    @Environment(MacData.self) private var data
    @Environment(Mailbox.self) private var mailbox
    @Bindable private var agents = MacAgents.shared
    @State private var address = ""
    @State private var found = false
    @State private var asking: AgentTool?
    @State private var busy: AgentTool?
    @State private var problems: [AgentTool: String] = [:]
    @State private var key = ""

    var body: some View {
        Form {
            Section {
                t3
                ForEach(AgentTool.allCases) { tool in row(tool) }
                web
            } header: { Text("Send fix requests to") } footer: {
                Text("Agents can read fix requests and the emails they point to. Nothing else.")
            }
            ask
        }
        .task {
            agents.prepare(); agents.find()
            if address.isEmpty { address = agents.grant?.origin.text ?? "" }
            await agents.refresh(data)
            await look()
        }
        .onDisappear { key = "" }
        .alert("Add Mailcatcher’s tools to \(asking?.title ?? "this agent")?", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }), presenting: asking) { tool in
            Button("Add") { change(tool) { try await agents.addTools(tool, data) } }
            Button("Cancel", role: .cancel) {}
        } message: { tool in
            Text("Mailcatcher will run:\n\n\(AgentTool.shown([tool.rawValue] + tool.adding(MacAgents.mcatch)))\n\nIt also saves a connection that can only read fix requests and their emails.")
        }
    }

    /// Fills in this Mac's own T3 Code when it answers. Reads public details only.
    private func look() async {
        guard address.isEmpty, agents.grant == nil, let origin = try? AgentOrigin(T3Code.local),
              (try? await AgentSignIn(origin: origin, http: AgentHTTP(timeout: 3)).discover()) != nil, address.isEmpty else { return }
        address = T3Code.local
        found = true
    }

    @ViewBuilder private var t3: some View {
        if let grant = agents.grant {
            LabeledContent {
                Button("Disconnect") { Task { await agents.disconnectT3(); address = grant.origin.text } }
            } label: { name("T3 Code", grant.live ? "Connected to \(grant.origin.text)" : "Your sign-in has ended. Disconnect, then connect again.", good: grant.live) }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    name("T3 Code", agents.connecting ? "Finish signing in with your browser." : found ? "Found on this Mac." : "Starts a thread in the matching project.")
                    Spacer()
                    if agents.connecting { ProgressView().controlSize(.small); Button("Cancel") { agents.cancelSignIn() } }
                    else { Button("Connect") { agents.connectT3(address) }.disabled(address.trimmingCharacters(in: .whitespaces).isEmpty) }
                }
                TextField("Address", text: $address, prompt: Text("https://t3.example.com")).labelsHidden().textFieldStyle(.roundedBorder)
                    .disabled(agents.connecting).onSubmit { agents.connectT3(address) }.accessibilityLabel("T3 Code address")
                if let problem = agents.problem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout) }
            }
        }
    }

    private func row(_ tool: AgentTool) -> some View {
        let there = agents.tools[tool] != nil, added = agents.added.contains(tool)
        return VStack(alignment: .leading, spacing: 6) {
            LabeledContent {
                if busy == tool { ProgressView().controlSize(.small) }
                else if added { Button("Remove") { change(tool) { try await agents.removeTools(tool) } } }
                else { Button("Add Mailcatcher’s Tools…") { asking = tool }.disabled(!there || busy != nil || !agents.available(data)) }
            } label: { name(tool.title, added ? "Ready. Opens in Terminal in your code folder." : there ? "Installed on this Mac." : "Not found on this Mac.", good: added) }
            if let problem = problems[tool] { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout) }
        }
    }

    @ViewBuilder private var web: some View {
        if mailbox.relay != nil {
            if let address = agents.connector {
                LabeledContent {
                    CopyButton(title: "Copy Address", value: address)
                } label: { name("Claude and ChatGPT on the web", "Add \(address) as a connector. A code appears in Devices to approve.", good: true) }
            } else {
                name("Claude and ChatGPT on the web", "Off. On your relay, run mcatch agent-access enable --url with its HTTPS address.").textSelection(.enabled)
            }
        }
    }

    private var ask: some View {
        Section {
            Toggle("Ask about an email", isOn: Binding(get: { agents.askOn }, set: { on in agents.askOn = on && canAsk }))
                .disabled(!agents.askOn && !canAsk)
            Picker("Questions go to", selection: $agents.askCloud) {
                Text("This Mac").tag(false)
                Text("Your own provider").tag(true)
            }
            if agents.askCloud {
                Picker("Provider", selection: $agents.provider) { ForEach(AskProvider.allCases) { Text($0.title).tag($0) } }
                if agents.hasKey(agents.provider) {
                    LabeledContent("Key") { Text("In your Keychain").foregroundStyle(.secondary); Button("Remove") { try? agents.setKey(nil, agents.provider); agents.askOn = false } }
                } else {
                    LabeledContent("Key") {
                        SecureField("Key", text: $key).labelsHidden().textFieldStyle(.roundedBorder).frame(width: 190).onSubmit(saveKey)
                        Button("Save", action: saveKey).disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            } else if let problem = AskLocal.problem { Text(problem).foregroundStyle(.secondary) }
        } header: { Text("Questions") } footer: {
            Text(agents.askCloud ? "You see and approve what is sent each time. Attachments are never sent." : "Nothing leaves your Mac.")
        }
    }

    private var canAsk: Bool { agents.askCloud ? agents.hasKey(agents.provider) : AskLocal.problem == nil }
    private func saveKey() { try? agents.setKey(key, agents.provider); key = "" }

    private func name(_ title: String, _ detail: String, good: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(title)
                if good { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.system(size: 11)).accessibilityLabel("Connected") }
            }
            Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func change(_ tool: AgentTool, _ work: @escaping () async throws -> Void) {
        problems[tool] = nil
        busy = tool
        Task {
            defer { busy = nil }
            do { try await work() } catch { problems[tool] = error.localizedDescription }
        }
    }
}
#endif
