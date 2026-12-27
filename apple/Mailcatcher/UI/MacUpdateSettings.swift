#if os(macOS)
import SwiftUI

struct RestartUpdateButton: View {
    @Environment(MacUpdates.self) private var updates
    @Environment(\.controlSize) private var size

    let version: String

    var body: some View {
        Button {
            Task { await updates.install(version: version) }
        } label: {
            Text(updates.phase == .installing ? "Restarting…" : "Restart & Update")
                .font(size == .large ? .title3.weight(.medium) : .body)
                .frame(minWidth: size == .large ? 128 : nil, minHeight: size == .large ? 24 : nil)
        }
        .buttonStyle(.borderedProminent)
        .tint(.accentColor)
        .disabled(updates.phase != .idle || updates.ready?.version != version)
        .help("Restart Mailcatcher to install version \(version)")
        .accessibilityHint("Installs Mailcatcher \(version) and reopens the app")
    }
}

struct MacUpdateSettings: View {
    @Environment(MacUpdates.self) private var updates

    var body: some View {
        @Bindable var updates = updates
        Form {
            Section {
                HStack(spacing: 12) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable().frame(width: 48, height: 48)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Mailcatcher \(updates.current)").font(.headline)
                        Text(status).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if updates.phase != .idle {
                        ProgressView().controlSize(.small).accessibilityLabel(status)
                    }
                }
                if let issue = updates.issue {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if updates.configured, let last = updates.lastCheck {
                    LabeledContent("Last checked") {
                        Text(last, format: .dateTime.month().day().hour().minute())
                    }
                }
                HStack {
                    Button("Check for Updates…") { Task { await updates.check() } }
                        .disabled(!updates.configured || updates.phase != .idle)
                    Spacer()
                    if let release = updates.ready {
                        RestartUpdateButton(version: release.version)
                    }
                }
            }
            if let release = updates.ready { notes(for: release) }
            if let release = updates.installed { notes(for: release) }
            if updates.configured {
                Section {
                    Toggle("Automatically check for and download updates", isOn: $updates.automatic)
                        .disabled(updates.phase == .installing)
                        .onChange(of: updates.automatic) {
                            if updates.automatic { Task { await updates.check() } }
                        }
                } footer: {
                    Text(updates.automatic
                         ? "Mailcatcher checks GitHub at launch and every six hours. It verifies each download and waits for you to choose Restart & Update."
                         : "Choose Check for Updates to download and verify a new version. You decide when to restart.")
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private func notes(for release: ReleaseNotes) -> some View {
        if !release.highlights.isEmpty || release.notesURL != nil {
            Section("What’s new in \(release.version)") {
                if !release.highlights.isEmpty {
                    UpdateHighlights(items: release.highlights).padding(.vertical, 4)
                }
                if let url = release.notesURL { FullNotesLink(url: url) }
            }
        }
    }

    private var status: String {
        switch updates.phase {
        case .loading: return "Checking installed version…"
        case .checking: return "Checking for updates and preparing any new release…"
        case .installing: return "Installing the update…"
        case .idle:
            if !updates.configured { return "Updates are unavailable in this build." }
            if let release = updates.ready { return "Version \(release.version) is ready to install." }
            if updates.installFailed { return "Mailcatcher couldn’t install the update." }
            if updates.issue != nil { return "The update check failed." }
            if updates.checkedThisSession { return "Mailcatcher is up to date." }
            return "Automatic updates are off."
        }
    }
}
#endif
