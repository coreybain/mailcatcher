import SwiftUI

enum SettingsPage {
    case general, projects, devices, agents, local, updates
}

struct DeviceSettings: View {
    #if os(macOS)
    @Binding var page: SettingsPage
    @Environment(MacUpdates.self) private var updates
    #endif
    @Environment(Mailbox.self) private var mailbox
    @Environment(\.openURL) private var openURL
    @AppStorage("MailcatcherFleetURL") private var fleetAddress = Bundle.main.object(forInfoDictionaryKey: "MailcatcherFleetURL") as? String ?? ""
    @State private var server = ""
    @State private var manual = false
    @State private var token = ""
    @State private var useToken = false
    @State private var name = ""
    @State private var request: PairRequest?
    @State private var approval: PairRequest?
    @State private var error: String?
    @State private var connecting: Task<Void, Never>?
    @State private var disconnecting = false

    var body: some View {
        settings
            .task { await mailbox.refresh() }
            .onAppear {
                #if os(macOS)
                name = Listener.computerName
                #else
                name = UIDevice.current.name
                #endif
            }
            .onDisappear {
                connecting?.cancel()
                token = ""
            }
            .alert("Disconnect this reader?", isPresented: $disconnecting) {
                Button("Disconnect", role: .destructive) {
                    Task {
                        do { try await mailbox.disconnect() }
                        catch { self.error = error.localizedDescription }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes the saved relay key and cached mail from this device. Your workstations will keep uploading.")
            }
            .alert("Approve device?", isPresented: Binding(get: { approval != nil }, set: { if !$0 { approval = nil } }), presenting: approval) { pair in
                Button("Approve") {
                    Task {
                        do {
                            try await mailbox.relay?.approve(pair)
                            await mailbox.refresh()
                            error = nil
                        } catch { self.error = error.localizedDescription }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { pair in
                let access = switch pair.role {
                case "reader": "Read all recent mail and approve new devices."
                case "uploader": "Upload mail from this workstation."
                case "fixer": "Read fix requests and the emails they point to, and reply to them. Nothing else."
                default: "Update Mailcatcher before you approve this. It does not know what this device can do."
                }
                Text("\(pair.name ?? "Device") · \(pair.role ?? "Unknown")\n\(access)\n\nOnly approve if the other device shows \(pair.code).")
            }
    }

    private var settings: some View {
        #if os(macOS)
        TabView(selection: $page) {
            Form {
                NotificationSettings()
                ImagePrivacySettings()
            }
            .tabItem { Label("General", systemImage: "gearshape") }
            .tag(SettingsPage.general)

            ProjectSettings()
                .tabItem { Label("Projects", systemImage: "folder") }
                .tag(SettingsPage.projects)

            devices
                .tabItem { Label("Devices", systemImage: "laptopcomputer.and.iphone") }
                .tag(SettingsPage.devices)

            MacAgentSettings()
                .tabItem { Label("Agents", systemImage: "hand.point.up.left") }
                .tag(SettingsPage.agents)

            LocalSettings(page: $page)
                .tabItem { Label("This Mac", systemImage: "desktopcomputer") }
                .tag(SettingsPage.local)

            MacUpdateSettings()
                .tabItem { Label("Updates", systemImage: "arrow.down.circle") }
                .tag(SettingsPage.updates)
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        .frame(width: 550, height: pageHeight)
        .onChange(of: MacAgents.shared.wantsSettings, initial: true) {
            if MacAgents.shared.wantsSettings { page = .agents; MacAgents.shared.wantsSettings = false }
        }
        #else
        SheetFrame(title: "Devices") {
            devices.toolbar {
                ToolbarItem(placement: .automatic) {
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await mailbox.refresh() } }
                        .disabled(mailbox.refreshing)
                }
            }
        }
        #endif
    }

    #if os(macOS)
    private var pageHeight: CGFloat {
        switch page {
        case .general: 265
        case .projects: mailbox.projects.contains(where: { $0 != "Unsorted" }) || !ProjectMatcher.suggestions(in: mailbox.messages).isEmpty ? 360 : 148
        case .devices:
            if mailbox.relay != nil { 540 } else { manual ? 340 : 260 }
        case .agents: 600
        case .local: 380
        case .updates: updates.ready != nil || updates.installed?.highlights.isEmpty == false ? 410 : 320
        }
    }
    #endif

    private var devices: some View {
        Form {
            if let relay = mailbox.relay {
                if !mailbox.pending.isEmpty || mailbox.approvalError != nil { approvals }
                FleetMapSection(relay: relay)
            } else {
                connectionForm
            }
            #if os(iOS)
            NotificationSettings()
            ImagePrivacySettings()
            #endif
            if let relay = mailbox.relay { relaySection(relay) }
            if let error {
                Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
            }
        }
        .formStyle(.grouped)
    }

    private func relaySection(_ client: Client) -> some View {
        Section {
            if let error = mailbox.fleet.error { Text(error).foregroundStyle(.orange) }
            ExpiredUploads(count: mailbox.fleet.status?.expiredUploads)
            #if os(macOS)
            DisclosureGroup("Relay details") { relayDetails(client) }
            #else
            relayDetails(client)
            #endif
        } header: {
            #if os(iOS)
            Text("Relay")
            #endif
        }
    }

    @ViewBuilder private func relayDetails(_ client: Client) -> some View {
        Text(client.base.absoluteString).textSelection(.enabled)
        if let last = mailbox.fleet.lastRefresh {
            LabeledContent("Last refresh") { Text(last, style: .relative) }
        }
        if let hours = mailbox.fleet.status?.retentionHours {
            LabeledContent("Encrypted history", value: "\(hours) hours")
        }
        Button("Disconnect Reader…", role: .destructive) { disconnecting = true }
    }

    private var approvals: some View {
        Section("Pairing requests") {
            if let error = mailbox.approvalError { Text(error).foregroundStyle(.orange) }
            else if mailbox.pending.isEmpty { Text("No devices waiting for approval.").foregroundStyle(.secondary) }
            ForEach(mailbox.pending) { pair in
                HStack {
                    VStack(alignment: .leading) {
                        Text(pair.name ?? "Unnamed device").font(.headline)
                        Text((pair.role ?? "Unknown").capitalized).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(pair.code).monospacedDigit().bold()
                    Button("Review") { approval = pair }
                }
            }
        }
    }

    private var connectionForm: some View {
        Section {
            if let request {
                code(request)
                if request.signIn != nil, let url = try? request.approvalURL() {
                    Text("Compare the code in Webbuildr, then approve this reader. The request expires in ten minutes.")
                    Link("Return to Webbuildr", destination: url)
                } else {
                    Text("Compare this code on a paired device, then approve in Devices within two minutes.")
                }
            } else {
                if fleetAddress.isEmpty || manual {
                    TextField("Fleet address", text: $server).addressInput()
                        .disabled(connecting != nil)
                }
                if !manual || !useToken {
                    TextField("Device name", text: $name).disabled(connecting != nil)
                }
                if manual {
                    Picker("Connect with", selection: $useToken) {
                        Text("Device approval").tag(false)
                        Text("Owner token").tag(true)
                    }.pickerStyle(.segmented).disabled(connecting != nil)
                    if useToken {
                        SecureField("Relay owner token", text: $token).disabled(connecting != nil)
                    }
                }
            }
            if connecting != nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(request == nil ? "Connecting…" : "Waiting for approval…")
                    Spacer()
                    Button("Cancel") { connecting?.cancel() }
                }
            } else {
                Button(manual ? (useToken ? "Connect" : "Request Pairing") : "Continue with Webbuildr") { connect() }
                    .disabled(destination.isEmpty || (manual && useToken ? token.isEmpty : name.isEmpty))
                    .buttonStyle(.borderedProminent)
                Button(manual ? "Use Webbuildr" : "Other connection options") {
                    if !manual && server.isEmpty { server = fleetAddress }
                    token = ""
                    error = nil
                    manual.toggle()
                }.buttonStyle(.borderless)
            }
            if let issue = mailbox.credentialError { Text(issue).foregroundStyle(.orange) }
        } header: {
            Text("Connect your fleet")
        } footer: {
            if manual {
                Text("Approve on another reader or run mcatch approve --code CODE on your relay.")
            } else if fleetAddress.isEmpty {
                Text("Paste the fleet address from a trusted reader’s Fleet map. You only need it once.")
            } else {
                Text("Sign in with your invited email. This device can read recent mail and approve new devices.")
            }
        }
    }

    private var destination: String { manual || fleetAddress.isEmpty ? server : fleetAddress }

    private func code(_ request: PairRequest) -> some View {
        Text(request.code).monospacedDigit().font(.largeTitle.weight(.semibold)).tracking(4)
            .frame(maxWidth: .infinity).textSelection(.enabled)
    }

    private func connect() {
        error = nil
        connecting = Task {
            defer { connecting = nil; request = nil }
            do {
                let origin = destination
                var credential = token
                if !manual || !useToken {
                    let client = try Client(server: origin)
                    let pair = try await manual ? client.requestReader(name: name) : client.requestWebbuildr(name: name)
                    try Task.checkCancellation()
                    if !manual { openURL(try pair.approvalURL()) }
                    request = pair
                    credential = try await client.waitForApproval(pair)
                }
                let client = try Client(server: origin, token: credential)
                try await mailbox.connect(client)
                if !manual { fleetAddress = client.base.absoluteString }
                token = ""
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

private struct ExpiredUploads: View {
    let count: Int?
    var body: some View {
        if let count, count > 0 {
            Label(count == 1 ? "1 message expired before upload." : "\(count) messages expired before upload.",
                  systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        }
    }
}

#if os(macOS)
private struct LocalSettings: View {
    @Environment(Mailbox.self) private var mailbox
    @Binding var page: SettingsPage
    @State private var removeUploader = false
    @State private var error: String?

    var body: some View {
        let status = mailbox.nearby.status
        let address = status?.smtp ?? "127.0.0.1:1025"
        Form {
            Section {
                LabeledContent("Mail capture") {
                    AvailabilityDot(active: mailbox.listening)
                    Text(mailbox.listening ? "Listening" : mailbox.starting ? "Starting…" : "Offline")
                    if !mailbox.listening {
                        Button("Retry") { Task { await mailbox.startListener() } }.disabled(mailbox.starting)
                    }
                }
                LabeledContent("SMTP address") {
                    Text(address).textSelection(.enabled)
                    CopyButton(title: "Copy", value: address)
                }
                if let error = mailbox.nearby.error { Text(error).foregroundStyle(.secondary) }
            } footer: {
                Text("Use this SMTP address in your app to send test emails to Mailcatcher.")
            }

            if mailbox.listening || mailbox.usesSystemListener {
                Section("Uploads") {
                    if !mailbox.usesSystemListener {
                        UploadSettings()
                        if mailbox.relay == nil {
                            Button("Connect Fleet…") { page = .devices }
                        } else if status?.relayState == "pending" {
                            Button("Review Request…") { page = .devices }
                        }
                    }
                    if let state = status?.relayState {
                        LabeledContent("Status", value: state.capitalized)
                    }
                    if let count = status?.pending, count > 0 {
                        LabeledContent("Waiting to sync", value: "\(count)")
                    }
                    ExpiredUploads(count: status?.expiredUploads)
                    if let destination = status?.relayURL, !destination.isEmpty {
                        LabeledContent("Destination", value: destination).textSelection(.enabled)
                        if !mailbox.usesSystemListener {
                            Button("Unpair Uploader…", role: .destructive) { removeUploader = true }
                                .disabled(mailbox.changingUploads)
                        }
                    }
                    if let error { Text(error).foregroundStyle(.red) }
                }
            }
            if mailbox.usesSystemListener || (!mailbox.listening && !mailbox.starting) {
                Section("System listener") { SystemListenerPairing() }
            }
        }
        .alert("Unpair this uploader?", isPresented: $removeUploader) {
            Button("Unpair", role: .destructive) {
                Task {
                    do { try await mailbox.changeUploads(false, unpair: true) }
                    catch { self.error = error.localizedDescription }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Local capture and reading continue. You’ll need approval to upload again.")
        }
    }
}

private struct SystemListenerPairing: View {
    @Environment(Mailbox.self) private var mailbox
    @State private var pending: PairRequest?
    @State private var action: Task<Void, Never>?
    @State private var error: String?
    @State private var forgetting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if mailbox.usesSystemListener {
                Text("This Mac reads mail from a system listener. Its administrator manages uploads.").foregroundStyle(.secondary)
                Button("Forget System Listener…", role: .destructive) { forgetting = true }
            } else if let pending {
                let command = "sudo mcatch approve --relay=false --data-dir /private/var/db/mcatch-listener --code \(pending.code)"
                Text(pending.code).monospacedDigit().font(.title.bold()).tracking(3)
                Text("Approve this code on the Mac within two minutes. If you installed the system listener with the default data directory, run this in Terminal.")
                Text(verbatim: command).font(.callout.monospaced()).textSelection(.enabled)
                HStack {
                    CopyButton(title: "Copy Command", value: command)
                    Spacer()
                    Button("Cancel") { action?.cancel() }
                }
            } else {
                Text("If a system listener already captures mail on this Mac, pair with it to read that mail.").foregroundStyle(.secondary)
                Button("Pair with System Listener") { pair() }.disabled(action != nil)
            }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .onDisappear { action?.cancel() }
        .alert("Forget the system listener?", isPresented: $forgetting) {
            Button("Forget", role: .destructive) {
                Task {
                    do { try await mailbox.forgetSystemListener() }
                    catch { self.error = error.localizedDescription }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the local reader key. The system listener and your relay connection keep running.")
        }
    }

    private func pair() {
        error = nil
        action = Task {
            defer { action = nil; pending = nil }
            do {
                let client = try Client(server: Listener.address)
                let challenge = try await client.requestReader(name: "Mailcatcher for Mac")
                guard challenge.code.utf8.count == 6, challenge.code.utf8.allSatisfy({ 48...57 ~= $0 }) else {
                    throw ClientError("The local listener returned an invalid pairing code.")
                }
                pending = challenge
                let token = try await client.waitForApproval(challenge)
                try await mailbox.connectSystemListener(token)
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

struct UploadSettings: View {
    @Environment(Mailbox.self) private var mailbox
    @State private var error: String?

    var body: some View {
        let status = mailbox.nearby.status
        let state = status?.relayState ?? "off"
        let enabled = ["connecting", "connected", "offline", "pending"].contains(state)
        let needsPairing = !enabled && state != "paused"
        let supported = status?.canToggleUploads == true
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Upload from this Mac", isOn: Binding(get: { enabled }, set: { value in
                error = nil
                Task {
                    do { try await mailbox.changeUploads(value) }
                    catch { self.error = error.localizedDescription }
                }
            }))
            .toggleStyle(.switch)
            .foregroundStyle(.primary)
            .disabled(mailbox.changingUploads || !mailbox.listening || !supported || (needsPairing && mailbox.relay == nil))
            if let error { Text(error).foregroundStyle(.red) }
            if !mailbox.listening {
                Text("Waiting for the local listener.")
            } else if !supported {
                Text("Update the local listener to pause and resume uploads.")
            } else if state == "pending" {
                if let request = mailbox.uploadRequest {
                    Text("In Devices, approve the request with code \(request.code).")
                        .monospacedDigit()
                } else {
                    Text("Waiting for uploader approval. Turn this off to cancel.")
                }
            } else if needsPairing {
                Text(mailbox.relay == nil ? "Connect a fleet to upload local mail." :
                     "Turn on to request approval. The first sync includes recent local mail.")
            } else if state == "paused" {
                Text("Local capture continues. Mail still in the inbox will sync when you resume.")
            } else if let destination = status?.relayURL, mailbox.localUploader == nil {
                Text("Uploading to \(destination)").textSelection(.enabled)
            }
        }
        .foregroundStyle(.secondary)
    }
}
#endif

private struct NotificationSettings: View {
    @Environment(Mailbox.self) private var mailbox
    private var alerts: MailAlerts { mailbox.alerts }

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { alerts.enabled }, set: { value in
                Task { await alerts.setEnabled(value) }
            })) {
                #if os(macOS)
                Text("Notify me about new mail")
                #else
                Label("New mail", systemImage: "bell")
                #endif
            }.disabled(alerts.changing)
            if let notice = alerts.notice { Text(notice).foregroundStyle(.secondary) }
        } header: {
            Text("Notifications")
        } footer: {
            Text(delivery)
        }
    }

    private var delivery: String {
        #if os(macOS)
        return "Click a notification to open the email. Sender, recipient and message stay private."
        #else
        let privacy = "Alerts hide the sender, recipient and email content. Tap an alert to open that message."
        if alerts.pushActive { return privacy + " Background delivery is on." }
        if mailbox.relay == nil { return privacy + " Pair with a relay to receive mail." }
        return privacy + " Without push delivery, alerts work while the app is open."
        #endif
    }
}
