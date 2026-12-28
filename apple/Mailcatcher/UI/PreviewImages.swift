import SwiftUI

// An exact hostname is the unit of consent. A message can mix trusted logos
// with images from unrelated senders, including tracking pixels.
struct ImagePermissions: Equatable {
    var trusted: Set<String>
    var once: Set<String>

    init(saved: String, once: Set<String> = []) {
        trusted = Set(saved.split(separator: ",").map(String.init))
        self.once = once
    }

    func allowed(in hosts: [String]) -> [String] {
        hosts.filter { trusted.contains($0) || once.contains($0) }
    }

    var saved: String { trusted.sorted().joined(separator: ",") }
}

struct PreviewImages<Content: View>: View {
    @Environment(Mailbox.self) private var mailbox
    @AppStorage("TrustedImageHosts") private var saved = ""
    @State private var once = Set<String>()
    @State private var preview: ImagePreview?
    @State private var loaded = [String]()
    @State private var retry = 0
    @State private var failed = false

    let message: Message
    let anchor: String
    let active: Bool
    @ViewBuilder var content: (Message, ImageOptions?) -> Content

    private struct Request: Equatable {
        let id: String
        let hosts: [String]
        let retry: Int
    }

    var body: some View {
        let hosts = message.imageHosts ?? []
        let allowed = ImagePermissions(saved: saved, once: once).allowed(in: hosts)
        let request = Request(id: message.id, hosts: active ? allowed : [], retry: retry)
        let options = ImageOptions(hosts: hosts, saved: $saved, once: $once,
                                   failed: failed, retry: { retry += 1 })
        VStack(spacing: 0) {
            content(rendered(allowed), active && !hosts.isEmpty ? options : nil)
        }
        .task(id: request) {
            guard active else { return }
            failed = false
            guard !allowed.isEmpty else {
                loaded = []
                preview = nil
                return
            }
            if loaded == allowed, let preview, preview.failed == 0 { return }
            do {
                let result = try await mailbox.previewImages(message, using: anchor, hosts: allowed)
                try Task.checkCancellation()
                preview = result
                loaded = allowed
                failed = result.failed > 0
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }

    private func rendered(_ allowed: [String]) -> Message {
        var display = message
        if loaded == allowed, let preview { display.html = preview.html }
        return display
    }
}

struct ImageOptions: View {
    let hosts: [String]
    @Binding var saved: String
    @Binding var once: Set<String>
    let failed: Bool
    let retry: () -> Void

    var body: some View {
        let policy = ImagePermissions(saved: saved, once: once)
        let blocked = policy.allowed(in: hosts).count < hosts.count
        let title = failed ? "Retry images" : blocked ? "Load images" : "Images"
        Menu {
            if failed { Button("Retry Images", systemImage: "arrow.clockwise", action: retry) }
            Text("Loading an image can tell its host when you open this email.")
            ForEach(hosts, id: \.self) { host in
                Section {
                    if policy.trusted.contains(host) {
                        Button("Stop Trusting This Host", role: .destructive) {
                            var updated = policy
                            updated.trusted.remove(host)
                            once.remove(host)
                            saved = updated.saved
                        }
                    } else {
                        if !once.contains(host) {
                            Button("Load Once") { once.insert(host) }
                        }
                        Button("Always Allow") {
                            var updated = policy
                            updated.trusted.insert(host)
                            once.remove(host)
                            saved = updated.saved
                        }
                    }
                } header: { Text(verbatim: host) }
            }
        } label: {
            Label(title, systemImage: failed ? "exclamationmark.arrow.triangle.2.circlepath" : blocked ? "photo.badge.plus" : "photo")
                #if os(iOS)
                .labelStyle(.iconOnly)
                #endif
        }
        .fixedSize()
        .help(title)
        .accessibilityLabel(title)
    }
}

struct ImagePrivacySettings: View {
    @AppStorage("TrustedImageHosts") private var saved = ""

    var body: some View {
        let policy = ImagePermissions(saved: saved)
        #if os(macOS)
        if policy.trusted.isEmpty {
            Section {
                LabeledContent("External images", value: "Blocked by default")
            } header: {
                Text("Email privacy")
            } footer: {
                Text("Choose Load images → Always Allow in an email to trust a site. You can remove trusted sites here.")
            }
        }
        #endif
        if !policy.trusted.isEmpty {
            Section {
                ForEach(policy.trusted.sorted(), id: \.self) { host in
                    HStack {
                        Text(verbatim: host)
                        Spacer()
                        Button("Remove", role: .destructive) {
                            var updated = policy
                            updated.trusted.remove(host)
                            saved = updated.saved
                        }
                    }
                }
            } header: { Text("Trusted image hosts") }
            footer: { Text("Images from these hosts load automatically on this device. Other hosts need your permission.") }
        }
    }
}
