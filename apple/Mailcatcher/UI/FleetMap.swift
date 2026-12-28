import SwiftUI

private struct Port: PreferenceKey {
    static var defaultValue: [String: Anchor<CGPoint>] { [:] }
    static func reduce(value: inout [String: Anchor<CGPoint>], nextValue: () -> [String: Anchor<CGPoint>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

struct FleetDevice: Identifiable {
    let station: StationStatus
    let uploader: Bool
    let reader: StationStatus?
    let current: Bool
    let reachable: Bool
    let paused: Bool

    static func rows(status: ServiceStatus?, local: StationStatus?, paused: Bool, reachable: Bool) -> [FleetDevice] {
        let readers = status?.readers ?? []
        let current = readers.first { $0.id == status?.deviceID }
        let stations = status?.workstations ?? []
        let paired = stations.first { $0.id == local?.id }
        let machines = stations.map { station in
            let here = station.id == paired?.id
            return FleetDevice(station: station, uploader: true, reader: here ? current : nil,
                               current: here, reachable: reachable, paused: here && paused)
        }
        return machines + readers.compactMap { reader in
            if paired != nil && reader.id == current?.id { return nil }
            return FleetDevice(station: reader, uploader: false, reader: reader,
                               current: reader.id == current?.id, reachable: reachable, paused: false)
        }
    }

    var id: String { station.id }
    var active: Bool { reachable && (station.recent || reader?.recent == true) }
    var role: String { uploader ? (reader == nil ? "Uploader" : "Reader + uploader") : "Reader" }
    var tint: Color {
        guard active else { return .secondary }
        if !uploader || paused { return .blue }
        return (station.pending ?? 0) > 0 ? .orange : .green
    }
    var glyph: String {
        if uploader || station.name.localizedCaseInsensitiveContains("mac") { return stationGlyph(station.name) }
        if station.name.localizedCaseInsensitiveContains("ipad") { return "ipad" }
        return "iphone"
    }
    var summary: String {
        if !reachable { return "Status unknown" }
        if paused { return "Uploads paused" }
        if !station.recent { return uploader ? "Offline" : "Idle" }
        if !uploader { return current ? "This device" : "Reading" }
        if let count = station.pending, count > 0 { return "\(count) waiting" }
        return station.lastSync == nil ? "Connecting" : "Synced"
    }
}

struct FleetMapSection: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var selected: String?
    @State private var list = false
    let relay: Client

    private var status: ServiceStatus? { mailbox.fleet.status }
    private var reachable: Bool { mailbox.fleet.error == nil && status != nil }
    var body: some View {
        let nodes = FleetDevice.rows(status: status, local: mailbox.localUploader,
                                     paused: mailbox.nearby.status?.relayState == "paused", reachable: reachable)
        Section {
            HStack {
                Text(reachable ? "\(nodes.filter { $0.uploader && $0.active }.count) of \(status?.workstations?.count ?? 0) online" : "Relay unavailable")
                    .font(.subheadline.weight(.medium))
                Spacer()
                #if os(macOS)
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await mailbox.refresh() } }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Refresh devices")
                    .disabled(mailbox.refreshing)
                #endif
                if !typeSize.isAccessibilitySize {
                    Picker("View", selection: $list) {
                        Image(systemName: "point.3.connected.trianglepath.dotted").accessibilityLabel("Map").tag(false)
                        Image(systemName: "list.bullet").accessibilityLabel("List").tag(true)
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                }
            }
            if nodes.isEmpty {
                Text("Link a workstation to see its sync status here.").foregroundStyle(.secondary)
            } else if list || typeSize.isAccessibilitySize {
                ForEach(nodes) { device in
                    node(device)
                }
            } else {
                HStack(spacing: 32) {
                    VStack(spacing: 6) {
                        Image(systemName: "tray.2.fill")
                            .foregroundStyle(reachable ? Color.accentColor : .secondary)
                            .font(.title2).frame(width: 52, height: 52)
                            .background(.regularMaterial, in: Circle())
                            .overlay(Circle().stroke(Color.accentColor.opacity(0.34), lineWidth: 1.5))
                            .anchorPreference(key: Port.self, value: .trailing) { ["relay": $0] }
                        Text("Relay").font(.callout.bold())
                        Text(reachable ? "Online" : "Offline").font(.caption).foregroundStyle(.secondary)
                    }.accessibilityElement(children: .combine)
                    VStack(spacing: 9) {
                        ForEach(nodes) { node($0) }
                    }
                }
                .backgroundPreferenceValue(Port.self) { ports in
                    GeometryReader { proxy in
                        if let hub = ports["relay"] {
                            ForEach(nodes) { device in
                                if let anchor = ports[device.id] {
                                    wire(proxy[hub], proxy[anchor])
                                        .stroke(device.tint.opacity(0.58), style: StrokeStyle(lineWidth: 1.5, dash: device.active ? [] : [3, 4]))
                                }
                            }
                        }
                    }.allowsHitTesting(false)
                }
                .padding(.vertical, 6)
            }
            if let device = nodes.first(where: { $0.id == selected }) {
                FleetDetails(device: device)
            }
            #if os(macOS)
            if mailbox.local != nil, !mailbox.usesSystemListener {
                UploadSettings()
            }
            #endif
            DisclosureGroup("Link another device") {
                Text("On a new reader, choose Continue with Webbuildr. If asked, paste this fleet address.")
                CopyButton(title: "Copy Fleet Address", value: relay.base.absoluteString)
                if status?.webbuildr == true {
                    Text("On a Mac or Linux service, run the command and compare its code before approving.")
                    let origin = relay.base.absoluteString.replacingOccurrences(of: "'", with: "'\\''")
                    CopyButton(title: "Copy Link Command", value: "sudo mcatch link --url '\(origin)'")
                }
            }
        } header: {
            Text("Fleet map")
        }
    }

    private func wire(_ start: CGPoint, _ end: CGPoint) -> Path {
        let middle = (start.x + end.x) / 2
        return Path { path in
            path.move(to: start)
            path.addCurve(to: end, control1: CGPoint(x: middle, y: start.y), control2: CGPoint(x: middle, y: end.y))
        }
    }

    private func node(_ device: FleetDevice) -> some View {
        let chosen = selected == device.id
        return Button {
            selected = chosen ? nil : device.id
        } label: {
            HStack(spacing: 10) {
                Image(systemName: device.glyph).font(.title3).frame(width: 25)
                    .foregroundStyle(device.tint)
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(device.station.name).font(.callout.weight(.semibold)).lineLimit(2)
                        if device.current && device.uploader { Text("This Mac").font(.caption).foregroundStyle(.secondary) }
                    }
                    Text("\(device.role) · \(device.summary)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Circle().fill(device.tint).frame(width: 7, height: 7)
            }
            .padding(.horizontal, 10).padding(.vertical, 7).frame(minHeight: 46)
            .background(chosen ? Color.accentColor.opacity(0.09) : Color.secondary.opacity(0.055), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(chosen ? Color.accentColor : Color.secondary.opacity(0.16), lineWidth: chosen ? 1.5 : 1))
            .anchorPreference(key: Port.self, value: .leading) { [device.id: $0] }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .accessibilityHint("Shows connection details")
    }
}

private struct FleetDetails: View {
    let device: FleetDevice
    var body: some View {
        let station = device.station
        VStack(alignment: .leading, spacing: 8) {
            Text(station.name).font(.headline).textSelection(.enabled)
            if let seen = station.lastSeen.flatMap(Client.date) {
                LabeledContent("Last seen") { Text(seen, style: .relative) }
            } else { Text("No recent contact").foregroundStyle(.secondary) }
            if let reader = device.reader {
                Text("Can read recent mail and approve devices.").foregroundStyle(.secondary)
                if device.uploader, let seen = reader.lastSeen.flatMap(Client.date) {
                    LabeledContent("Reader last seen") { Text(seen, style: .relative) }
                }
            }
            if device.uploader {
                LabeledContent("Last sync", value: station.lastSync.flatMap(Client.date)?.formatted() ?? "No successful sync yet")
                LabeledContent("Waiting to sync", value: "\(station.pending ?? 0)")
                if let expired = station.expiredUploads, expired > 0 {
                    Text("\(expired) expired before upload").foregroundStyle(.orange)
                }
                if device.paused {
                    Text("Uploads are paused. Local capture continues.").foregroundStyle(.secondary)
                } else if !device.reachable || !station.recent {
                    Text("New mail may still be on the workstation.").foregroundStyle(.secondary)
                }
            }
        }.font(.callout)
    }
}
