import SwiftUI

#if os(macOS)
enum SettingsPage { case devices, updates }
#endif

struct DeviceSettings: View {
    #if os(macOS)
    @Binding var page: SettingsPage
    #endif
    @Environment(Mailbox.self) private var mailbox
    @State private var server = ""
    @State private var token = ""
    @State private var useToken = false
    @State private var name = ""
    @State private var request: PairRequest?
    @State private var approval: PairRequest?
    @State private var error: String?
    @State private var connecting: Task<Void, Never>?
    @State private var disconnecting = false

    var body: some View {
        #if os(macOS)
        SheetFrame(title: "Settings") {
            VStack(spacing: 0) {
                Picker("Settings", selection: $page) {
                    Text("Devices").tag(SettingsPage.devices)
                    Text("Updates").tag(SettingsPage.updates)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .padding(.top, 12)
                if page == .updates { MacUpdateSettings() }
                else { devices }
            }
        }
        #else
        SheetFrame(title: "Devices") { devices }
        #endif
    }

    private var devices: some View {
        Form {
            NotificationSettings()
            #if os(macOS)
            localSection
            #endif
            if let relay = mailbox.relay {
                relaySection(relay)
                approvals
                stations
            } else {
                connectionForm
            }
            if let error {
                Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
            }
        }
        .formStyle(.grouped)
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await mailbox.refresh() } }
                    .disabled(mailbox.refreshing)
            }
        }
        .task { await mailbox.refresh() }
        .onAppear {
            #if os(macOS)
            name = Host.current().localizedName ?? "My Mac"
            #else
            name = UIDevice.current.name
            #endif
        }
        .onDisappear { connecting?.cancel() }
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
            let access = pair.role == "reader" ? "Read all recent mail and approve new devices." : "Upload mail from this workstation."
            Text("\(pair.name ?? "Device") · \(pair.role ?? "Unknown")\n\(access)\n\nOnly approve if the other device shows \(pair.code).")
        }
    }

    #if os(macOS)
    private var localSection: some View {
        Section("This Mac") {
            LabeledContent("SMTP", value: mailbox.nearby.status?.smtp ?? "127.0.0.1:1025").textSelection(.enabled)
            HStack {
                AvailabilityDot(active: mailbox.listening)
                Text(mailbox.listening ? "Listening" : mailbox.starting ? "Starting" : "Offline")
                Spacer()
                if !mailbox.listening {
                    Button("Retry") { Task { await mailbox.startListener() } }.disabled(mailbox.starting)
                }
            }
            if let error = mailbox.nearby.error { Text(error).foregroundStyle(.secondary) }
            if let state = mailbox.nearby.status?.relayState {
                LabeledContent("Upload", value: state.capitalized)
            }
            if let address = mailbox.nearby.status?.relayURL, !address.isEmpty {
                LabeledContent("Destination", value: address).textSelection(.enabled)
            }
            if let count = mailbox.nearby.status?.pending, count > 0 {
                LabeledContent("Waiting to sync", value: "\(count)")
            }
            ExpiredUploads(count: mailbox.nearby.status?.expiredUploads)
            if mailbox.usesSystemListener || (!mailbox.listening && !mailbox.starting) {
                SystemListenerPairing()
            } else if let local = mailbox.local, mailbox.listening {
                UploadSettings(local: local, name: $name)
            }
        }
    }
    #endif

    private func relaySection(_ client: Client) -> some View {
        Section("Relay") {
            Text(client.base.absoluteString).textSelection(.enabled)
            if let error = mailbox.fleet.error { Text(error).foregroundStyle(.orange) }
            ExpiredUploads(count: mailbox.fleet.status?.expiredUploads)
            if let last = mailbox.fleet.lastRefresh {
                LabeledContent("Last refresh") { Text(last, style: .relative) }
            }
            if let hours = mailbox.fleet.status?.retentionHours {
                LabeledContent("Encrypted history", value: "\(hours) hours")
            }
            Button("Disconnect Reader", role: .destructive) { disconnecting = true }
        }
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

    private var stations: some View {
        Section("Workstations") {
            if (mailbox.fleet.status?.workstations ?? []).isEmpty {
                Text("No workstations have synced yet.").foregroundStyle(.secondary)
            }
            ForEach(mailbox.fleet.status?.workstations ?? []) { station in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label(station.name, systemImage: stationGlyph(station.name)).font(.headline)
                        Spacer()
                        AvailabilityDot(active: mailbox.online(deviceID: station.id))
                    }
                    if let date = station.lastSeen.flatMap(Client.date) {
                        LabeledContent("Last seen", value: date.formatted())
                    }
                    if let date = station.lastSync.flatMap(Client.date) {
                        LabeledContent("Last sync", value: date.formatted())
                    } else { Text("No successful sync recorded.") }
                    if let count = station.pending, count > 0 { Text("\(count) waiting to sync").foregroundStyle(.orange) }
                    ExpiredUploads(count: station.expiredUploads)
                    if !station.recent { Text("Offline or out of date. Some mail may still be on this workstation.").foregroundStyle(.secondary) }
                }
            }
        }
    }

    private var connectionForm: some View {
        Section {
            TextField("https://relay.example.com", text: $server).addressInput().disabled(connecting != nil)
            Picker("Connect with", selection: $useToken) {
                Text("Approval").tag(false)
                Text("Owner token").tag(true)
            }.pickerStyle(.segmented).disabled(connecting != nil)
            if useToken {
                SecureField("Relay owner token", text: $token).disabled(connecting != nil)
            } else {
                TextField("Device name", text: $name).disabled(connecting != nil)
            }
            if let request {
                code(request)
                Text("Compare this code on a paired device, then approve in Devices. The code expires after two minutes.").font(.callout)
            }
            if connecting != nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(request == nil ? "Connecting…" : "Waiting for approval…")
                    Spacer()
                    Button("Cancel") { connecting?.cancel() }
                }
            } else {
                Button(useToken ? "Connect" : "Request Pairing") { connect() }
                    .disabled(server.isEmpty || (useToken ? token.isEmpty : name.isEmpty))
                    .buttonStyle(.borderedProminent)
            }
            if let issue = mailbox.credentialError { Text(issue).foregroundStyle(.orange) }
        } header: {
            Text("Connect to a relay")
        } footer: {
            Text("For your first device, run mcatch approve --code CODE on the relay host using the six digits shown here. A paired reader can read recent mail and approve more devices.")
        }
    }

    private func code(_ request: PairRequest) -> some View {
        Text(request.code).monospacedDigit().font(.largeTitle.weight(.semibold)).tracking(4)
            .frame(maxWidth: .infinity).textSelection(.enabled)
    }

    private func connect() {
        error = nil
        connecting = Task {
            defer { connecting = nil; request = nil }
            do {
                var credential = token
                if !useToken {
                    let client = try Client(server: server)
                    let pair = try await client.requestReader(name: name)
                    request = pair
                    credential = try await client.waitForApproval(pair)
                }
                let client = try Client(server: server, token: credential)
                try await mailbox.connect(client)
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
private struct SystemListenerPairing: View {
    @Environment(Mailbox.self) private var mailbox
    @State private var pending: PairRequest?
    @State private var action: Task<Void, Never>?
    @State private var error: String?
    @State private var forgetting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if mailbox.usesSystemListener {
                Text("Paired with the system listener as a reader. Manage its uploads on the workstation.").foregroundStyle(.secondary)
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
                Text("Already running a listener at boot? Pair as a reader to use it without starting another one.").foregroundStyle(.secondary)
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

private struct UploadSettings: View {
    @Environment(Mailbox.self) private var mailbox
    let local: Client
    @Binding var name: String
    @State private var upload: PairRequest?
    @State private var stopping = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            let state = mailbox.nearby.status?.relayState ?? "off"
            if state == "pending", let upload {
                Text("Match this code before approving the uploader below.").font(.callout)
                Text(upload.code).monospacedDigit().font(.title.bold()).tracking(3)
            } else if ["off", "expired", "revoked"].contains(state), let relay = mailbox.relay {
                TextField("Workstation name", text: $name)
                Button("Pair This Mac for Uploads") {
                    Task {
                        busy = true
                        defer { busy = false }
                        do {
                            upload = try await local.requestUpload(to: relay.base, name: name)
                            await mailbox.refresh()
                            error = nil
                        } catch { self.error = error.localizedDescription }
                    }
                }.disabled(name.isEmpty || busy)
            }
            if ["connected", "offline", "revoked", "pending"].contains(state) {
                Button("Stop Uploading…", role: .destructive) { stopping = true }.disabled(busy)
            }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .alert("Stop uploading from this Mac?", isPresented: $stopping) {
            Button("Stop Uploading", role: .destructive) {
                Task {
                    busy = true
                    defer { busy = false }
                    do {
                        try await local.stopUploads()
                        upload = nil
                        error = nil
                        await mailbox.refresh()
                    } catch { self.error = error.localizedDescription }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Local capture continues. Previously synced mail stays on the relay until it expires. Pair this Mac again to resume uploads.")
        }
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
                Label("New mail", systemImage: "bell")
            }.disabled(alerts.changing)
            if let notice = alerts.notice { Text(notice).foregroundStyle(.secondary) }
        } header: {
            Text("Notifications")
        } footer: {
            Text(delivery)
        }
    }

    private var delivery: String {
        let privacy = "Alerts hide the sender, recipient and email content. Tap an alert to open that message."
        #if os(macOS)
        if alerts.liveActive { return privacy + " Live updates from your relay are on while Mailcatcher runs." }
        return privacy + " Mailcatcher checks for new mail every four seconds while it’s running."
        #else
        if alerts.pushActive { return privacy + " Background delivery is on." }
        if mailbox.relay == nil { return privacy + " Pair with a relay to receive mail." }
        return privacy + " Without push delivery, alerts work while the app is open."
        #endif
    }
}
