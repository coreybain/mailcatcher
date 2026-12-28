#if os(macOS)
import SwiftUI

struct MacFleet: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacState.self) private var state
    private let work = MacFleetWork.shared

    var body: some View {
        let stations = mailbox.fleetStations, rows = UpdateRow.plan(mailbox)
        VStack(spacing: 0) {
            WideHeader(title: "Fleet") {
                Button("Find Missing Email…") { state.panel = .trace("") }.buttonStyle(.mac)
                if mailbox.relay != nil, !stations.isEmpty { updateButton(rows.filter { $0.kind != .current }.count) }
            }
            if stations.isEmpty {
                FleetEmpty(symbol: "point.3.connected.trianglepath.dotted", title: mailbox.relay == nil ? "No workstations yet" : "Link your first workstation",
                           detail: mailbox.relay == nil ? "Connect to a relay in Settings, Devices, to see every workstation here." : "Run the link command on a Mac or Linux workstation, then approve it here.") {
                    if mailbox.relay == nil { SettingsLink { Text("Open Settings…") }.buttonStyle(.mac(primary: true)) } else { LinkButtons() }
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(headline(stations)).foregroundStyle(mailbox.relay != nil && !mailbox.relayAnswers ? Look.warn : Look.muted)
                            .frame(minHeight: 17.6).padding(.bottom, 2)
                        // Left column first, then right, the way the map reads.
                        let left = stations.enumerated().filter { $0.offset % 2 == 0 }.map(\.element), right = stations.enumerated().filter { $0.offset % 2 == 1 }.map(\.element)
                        FleetMap(left: left, right: right)
                        FleetTable(stations: left + right, outdated: Set(rows.filter { $0.kind != .current && $0.station.facts.version != nil }.map(\.id))).padding(.top, 10)
                    }
                    .padding(EdgeInsets(top: 16, leading: 18, bottom: 24, trailing: 18))
                }
            }
        }
    }

    private func headline(_ stations: [FleetStation]) -> String {
        guard mailbox.relay != nil else { return "Only this Mac. Connect a relay to see other workstations." }
        guard mailbox.relayAnswers else {
            let since = mailbox.fleet.lastRefresh.map { " since \(FleetStation.moment($0))" } ?? ""
            return "The relay hasn’t answered\(since). Workstations keep capturing."
        }
        let online = stations.filter(\.online).count
        return "\(online) of \(stations.count) \(stations.count == 1 ? "workstation" : "workstations") online"
    }

    @ViewBuilder private func updateButton(_ count: Int) -> some View {
        if work.update.running {
            Button { state.panel = .update } label: { Spinner(size: 11); Text("Updating…") }.buttonStyle(.mac)
        } else if count > 0 {
            Button("Update \(count) \(count == 1 ? "Workstation" : "Workstations")…") { state.panel = .update }.buttonStyle(.mac(primary: true))
        } else {
            Button {} label: { Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)); Text("Up to Date") }.buttonStyle(.mac).disabled(true)
        }
    }
}

extension UpdateRow {
    @MainActor static func plan(_ mailbox: Mailbox) -> [UpdateRow] {
        let stations = mailbox.fleetStations, here = mailbox.localUploader?.id
        let busy = here.map { (mailbox.nearby.status?.activeRuns ?? 0) > 0 ? Set([$0]) : [] } ?? []
        return plan(stations, target: target(mailbox), busy: busy, bundled: mailbox.usesSystemListener ? nil : here)
    }
    @MainActor static func target(_ mailbox: Mailbox) -> String? {
        FleetVersion.newest(app: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String, mailbox.fleetStations)
    }
}

// MARK: Map

/// The mock-up's drawing in its own units, 640 wide, scaled to the page.
private struct FleetMap: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacState.self) private var state
    let left: [FleetStation]
    let right: [FleetStation]

    var body: some View {
        let rows = max(left.count, right.count), height = max(190, CGFloat(rows) * 100 - 10), middle = height / 2
        GeometryReader { area in
            let k = area.size.width / 640
            ZStack(alignment: .topLeading) {
                Canvas { canvas, _ in
                    for (column, stations) in [left, right].enumerated() {
                        for (index, station) in stations.enumerated() {
                            let edge: CGFloat = column == 0 ? 208 : 432, hub: CGFloat = column == 0 ? 289 : 351, y = top(index, stations.count, height) + 27, bend = (edge + hub) / 2
                            var path = Path()
                            path.move(to: CGPoint(x: edge * k, y: y * k))
                            path.addCurve(to: CGPoint(x: hub * k, y: middle * k), control1: CGPoint(x: bend * k, y: y * k), control2: CGPoint(x: bend * k, y: middle * k))
                            let on = station.online && mailbox.relay != nil
                            canvas.stroke(path, with: .color(on ? Look.dot : Look.hint), style: StrokeStyle(lineWidth: 2 * k, dash: on ? [] : [4 * k, 5 * k]))
                        }
                    }
                }
                .accessibilityHidden(true)
                relay(k).position(x: 320 * k, y: middle * k)
                Group {
                    Text("Relay").font(.system(size: 13 * k, weight: .semibold)).position(x: 320 * k, y: (middle + 44.5) * k)
                    Text(relayText).font(.system(size: 11 * k)).foregroundStyle(trouble ? Look.warn : Look.muted).fixedSize().position(x: 320 * k, y: (middle + 60) * k)
                }
                .accessibilityHidden(true)
                ForEach(Array(left.enumerated()), id: \.element.id) { index, station in
                    node(station, k).offset(x: 12 * k, y: top(index, left.count, height) * k)
                }
                ForEach(Array(right.enumerated()), id: \.element.id) { index, station in
                    node(station, k).offset(x: 432 * k, y: top(index, right.count, height) * k)
                }
            }
        }
        .aspectRatio(640 / height, contentMode: .fit)
    }

    private func top(_ index: Int, _ count: Int, _ height: CGFloat) -> CGFloat {
        height / 2 + (CGFloat(index) - CGFloat(count - 1) / 2) * 100 - 27
    }

    private var trouble: Bool { mailbox.relay != nil && !mailbox.relayAnswers }
    private var relayText: String {
        guard mailbox.relay != nil else { return "Not connected" }
        guard mailbox.relayAnswers else { return "Not answering" }
        let readers = mailbox.fleet.status?.readers?.count ?? 0
        return "Online, \(readers) \(readers == 1 ? "reader" : "readers")"
    }

    private func relay(_ k: CGFloat) -> some View {
        let on = mailbox.relayAnswers && mailbox.relay != nil, chosen = state.station == FleetRelayPanel.id
        return Button { state.station = chosen ? nil : FleetRelayPanel.id } label: {
            Circle().fill(Look.base).overlay { if chosen { Circle().fill(Look.selection) } }
                .overlay { Circle().stroke(chosen ? Look.accent : on ? Look.dot : Look.hint, style: StrokeStyle(lineWidth: 2 * k, dash: on ? [] : [4 * k, 5 * k])) }
                .overlay { Image(systemName: "server.rack").font(.system(size: 19 * k)).foregroundStyle(on ? Look.blue : Look.hint) }
                .frame(width: 62 * k, height: 62 * k).contentShape(.circle)
        }
        .buttonStyle(.plain).disabled(mailbox.relay == nil).accessibilityLabel("Relay, \(relayText)").help("Readers and linking")
    }

    private func node(_ station: FleetStation, _ k: CGFloat) -> some View {
        let chosen = state.station == station.id
        return Button { state.station = chosen ? nil : station.id } label: {
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 11 * k).fill(chosen ? Look.selection : Look.base)
                RoundedRectangle(cornerRadius: 11 * k).stroke(chosen ? Look.accent : Look.edge, lineWidth: 1.2 * k)
                Image(systemName: stationGlyph(station.name)).font(.system(size: 16 * k)).foregroundStyle(station.online ? Look.green : Look.hint)
                    .frame(width: 24 * k, height: 24 * k).offset(x: 12 * k, y: 15 * k)
                Text(station.name).font(.system(size: 13 * k, weight: .semibold)).lineLimit(1).frame(width: 144 * k, alignment: .leading).offset(x: 46 * k, y: 11.4 * k)
                Text(station.summary).font(.system(size: 11 * k)).foregroundStyle(station.needsAttention ? Look.warn : Look.muted).lineLimit(1)
                    .frame(width: 144 * k, alignment: .leading).offset(x: 46 * k, y: 29.4 * k)
            }
            .frame(width: 196 * k, height: 54 * k).contentShape(.rect(cornerRadius: 11 * k))
        }
        .buttonStyle(.plain).accessibilityLabel("\(station.name), \(station.summary)").accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

// MARK: Table

private struct FleetTable: View {
    @Environment(MacState.self) private var state
    let stations: [FleetStation]
    let outdated: Set<String>
    @State private var hovered: String?
    private static let titles = ["Workstation", "Version", "Running for", "Free space", "Today", "Waiting"]

    var body: some View {
        TimelineView(.everyMinute) { clock in
            FleetTableLayout(columns: Self.titles.count) {
                ForEach(Self.titles, id: \.self) { title in
                    Text(title).type(11, .semibold).foregroundStyle(Look.hint).fixedSize().frame(minHeight: 25).padding(.trailing, 9)
                }
                ForEach(stations) { station in
                    cells(station, clock.date).frame(minHeight: 34).padding(.trailing, 9).allowsHitTesting(false).accessibilityHidden(true)
                    Button { state.station = state.station == station.id ? nil : station.id } label: {
                        (hovered == station.id ? Look.wash : .clear).topEdge().contentShape(.rect)
                    }
                    .buttonStyle(.plain).onHover { hovered = $0 ? station.id : hovered == station.id ? nil : hovered }
                    .accessibilityLabel(spoken(station, clock.date)).layoutValue(key: FullRow.self, value: true).zIndex(-1)
                }
            }
        }
        .type(12.5).monospacedDigit().lineLimit(1)
    }

    @ViewBuilder private func cells(_ station: FleetStation, _ now: Date) -> some View {
        HStack(spacing: 7) { StatusDot(state: station.online ? .on : .off); Text(station.name).fontWeight(.semibold) }.fixedSize()
        Text(station.version).foregroundStyle(outdated.contains(station.id) ? Look.warn : Look.ink).fixedSize()
        Text(station.runningFor(now: now)).fixedSize()
        Text(station.space).foregroundStyle(station.lowSpace ? Look.warn : Look.ink).fixedSize()
        Text(station.today).fixedSize()
        Text(station.waitingText).foregroundStyle(station.waiting > 0 ? Look.warn : Look.ink).fixedSize()
    }

    private func spoken(_ station: FleetStation, _ now: Date) -> String {
        func say(_ text: String) -> String { text == FleetStation.dash ? "not reported" : text }
        return "\(station.name), \(station.online ? "online" : "offline"), version \(say(station.version)), running for \(say(station.runningFor(now: now))), free space \(say(station.space)), today \(say(station.today)), waiting \(say(station.waitingText))"
    }
}

private struct FullRow: LayoutValueKey { static let defaultValue = false }

/// Sizes columns like an HTML table: each gets its content's width, and spare
/// room is shared in proportion.
private struct FleetTableLayout: Layout {
    let columns: Int

    private func split(_ subviews: Subviews) -> (cells: [LayoutSubview], rows: [LayoutSubview]) {
        (subviews.filter { !$0[FullRow.self] }, subviews.filter { $0[FullRow.self] })
    }
    private func measure(_ cells: [LayoutSubview], _ width: CGFloat?) -> (widths: [CGFloat], heights: [CGFloat]) {
        let sizes = cells.map { $0.sizeThatFits(.unspecified) }
        var widths = Array(repeating: CGFloat(0), count: columns), heights = [CGFloat]()
        for (index, size) in sizes.enumerated() {
            widths[index % columns] = max(widths[index % columns], size.width)
            if index % columns == 0 { heights.append(0) }
            heights[index / columns] = max(heights[index / columns], size.height)
        }
        let natural = widths.reduce(0, +)
        if let width, natural > 0 { widths = widths.map { $0 / natural * width } }
        return (widths, heights)
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let (widths, heights) = measure(split(subviews).cells, proposal.width)
        return CGSize(width: widths.reduce(0, +), height: heights.reduce(0, +))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (cells, rows) = split(subviews), (widths, heights) = measure(cells, bounds.width)
        var y = bounds.minY
        for (row, height) in heights.enumerated() {
            var x = bounds.minX
            for column in 0..<columns where row * columns + column < cells.count {
                cells[row * columns + column].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: widths[column], height: height))
                x += widths[column]
            }
            if row > 0, row <= rows.count { rows[row - 1].place(at: CGPoint(x: bounds.minX, y: y), proposal: ProposedViewSize(width: bounds.width, height: height)) }
            y += height
        }
    }
}

// MARK: Panel

struct MacStationPanel: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacState.self) private var state

    var body: some View {
        if state.station == FleetRelayPanel.id { FleetRelayPanel() }
        else if let station = mailbox.fleetStations.first(where: { $0.id == state.station }) { StationDetails(station: station).id(station.id) }
        else {
            VStack(spacing: 0) {
                PanelTop(symbol: "questionmark.circle", title: "Not in your fleet", detail: "It may have been paired again.", warn: false)
                Spacer()
            }
        }
    }
}

private struct PanelTop: View {
    @Environment(MacState.self) private var state
    let symbol: String
    let title: String
    let detail: String
    let warn: Bool
    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: symbol).font(.system(size: 17)).foregroundStyle(Look.muted).frame(width: 22)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).type(14, .bold).frame(minHeight: 18.9).lineLimit(1).textSelection(.enabled)
                Text(detail).fleetSmall().foregroundStyle(warn ? Look.warn : Look.muted).lineLimit(1)
            }
            Spacer(minLength: 0)
            IconButton("Close", "xmark", size: 13) { state.station = nil }.keyboardShortcut(.cancelAction)
        }
        .padding(EdgeInsets(top: 11, leading: 12, bottom: 9, trailing: 12)).bottomEdge()
    }
}

private struct StationDetails: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacPersonal.self) private var personal
    let station: FleetStation

    var body: some View {
        VStack(spacing: 0) {
            PanelTop(symbol: stationGlyph(station.name), title: station.name, detail: standing, warn: station.reachable && !station.online)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    FleetFactList(facts: facts)
                    if let note { Text(note).fleetSmall().foregroundStyle(Look.muted).padding(.top, 9) }
                    if mailbox.relay != nil {
                        FleetHeading("Diagnostics")
                        DiagnosticsBox(station: station)
                        FleetHeading("Alerts")
                        alerts
                    }
                }
                .padding(EdgeInsets(top: 12, leading: 13, bottom: 20, trailing: 13)).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var standing: String {
        if !station.reachable { return "Status unknown" }
        if station.online { return station.paused ? "Online, uploads paused" : "Online" }
        return station.seen.map { "Not reporting since \(FleetStation.moment($0))" } ?? "Hasn’t reported yet"
    }

    private var facts: [FleetFactList.Fact] {
        let old = !station.online && station.facts.pending != nil
        var list: [FleetFactList.Fact] = [
            .init("Version", station.version), .init("Free space", station.space, warn: station.lowSpace),
            .init("Waiting to upload", (station.facts.pending.map(String.init) ?? FleetStation.dash) + (old ? " at last report" : ""))
        ]
        if mailbox.relay != nil { list.append(.init("Managed from", manager)) }
        // These only matter when something is off.
        if station.waiting > 0 || !station.online, mailbox.relay != nil {
            list.append(.init("Last sync", station.clear.map { FleetStation.moment($0) } ?? "None yet"))
        }
        if let lost = station.facts.expiredUploads, lost > 0 { list.append(.init("Expired before upload", FleetStation.emails(lost), warn: true)) }
        return list
    }

    private var manager: String {
        guard station.facts.managed == true else { return station.facts.version == nil ? FleetStation.dash : "That computer only" }
        let status = mailbox.fleet.status
        return status?.readers?.first { $0.id == status?.deviceID }?.name ?? "Any paired reader"
    }

    private var note: String? {
        if station.paused { return "Uploads are paused. Local capture continues." }
        if station.reachable, !station.online { return "New mail may still be on the workstation." }
        return nil
    }

    @ViewBuilder private var alerts: some View {
        let choice = Binding { personal.alerts(for: station.id) } set: { value in
            personal.setAlerts(value, for: station.id)
            Task { await FleetWatch.shared.authorize() }
        }
        RowBox {
            HStack(spacing: 5) {
                Text("When it stops reporting for").fleetLine().frame(maxWidth: .infinity, alignment: .leading)
                FleetSelect(title: "Alert after", options: [2, 5, 15].map { ($0, "\($0) minutes") }, selection: choice.minutes)
            }
            Toggle(isOn: choice.queue) { Text("When more than \(OutageTracker.queueLimit) emails wait").frame(maxWidth: .infinity, alignment: .leading) }.toggleStyle(InboxSwitch()).frame(minHeight: 18)
        }
        Text("For \(station.name) only. You get one alert per outage.").fleetSmall().foregroundStyle(Look.muted).padding(.horizontal, 3).padding(.top, 7)
        if FleetWatch.shared.muted {
            HStack(spacing: 6) {
                Text("Notifications are off for Mailcatcher.").fleetSmall().foregroundStyle(Look.warn)
                Button("Turn On…") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") { NSWorkspace.shared.open(url) }
                }.buttonStyle(.macLink(11.5))
            }
            .padding(.horizontal, 3).padding(.top, 6)
        }
    }
}

struct DiagnosticsBox: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacData.self) private var data
    let station: FleetStation
    private let work = MacFleetWork.shared

    static func title(_ name: String) -> String {
        switch name {
        case "smtp": "SMTP port 1025 answers"
        case "capture": "Test email is captured"
        case "space": "Free space"
        case "upload": "Upload reaches the relay"
        default: "Clock matches the relay"
        }
    }

    var body: some View {
        if let diagnosis = work.diagnosis, diagnosis.station == station.id {
            VStack(spacing: 0) {
                ForEach(diagnosis.steps) { step in
                    row(step).overlay(alignment: .top) { if step.id != diagnosis.steps.first?.id { Look.edge.frame(height: 1).padding(.leading, 11) } }
                }
            }
            .background(Look.box, in: .rect(cornerRadius: 9))
            if !diagnosis.running { result(diagnosis).padding(.top, 9) }
        } else if let block {
            VStack(alignment: .leading, spacing: 8) {
                Text(block.reason).fleetSmall().foregroundStyle(Look.muted)
                if let command = block.command {
                    Text(verbatim: command).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    FleetCopyButton("Copy Command", text: command)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 3)
        } else {
            Button { run() } label: { Image(systemName: "waveform.path.ecg").font(.system(size: 12.5)); Text("Run Diagnostics") }
                .buttonStyle(.mac(fill: true)).disabled(!station.online || work.diagnosis?.running == true)
        }
    }

    private var block: (reason: String, command: String?)? {
        guard station.reachable else { return ("Diagnostics need the relay, and it isn’t answering.", nil) }
        if !data.supports("fleet") { return ("Update the relay to run diagnostics from here.", nil) }
        if station.facts.version == nil { return ("This workstation is too old to check from here. Run this on it:", UpdateRow.update) }
        if station.facts.managed != true { return ("Remote management is off there. To turn it on, run this on that computer:", UpdateRow.enable) }
        return nil
    }

    private func run() {
        guard let relay = mailbox.relay else { return }
        Task { await work.diagnose(station.id, relay) }
    }

    private func row(_ step: FleetCommand.Step) -> some View {
        let done = step.state == "ok" || step.state == "problem"
        return HStack(spacing: 9) {
            Group {
                switch step.state {
                case "running": Spinner()
                case "ok": Image(systemName: "checkmark").foregroundStyle(Look.green)
                case "problem": Image(systemName: "exclamationmark.triangle").foregroundStyle(Look.warn)
                default: StatusDot(state: .off).accessibilityLabel("Not checked yet")
                }
            }
            .font(.system(size: 12)).frame(width: 15)
            VStack(alignment: .leading, spacing: 0) {
                Text(Self.title(step.name)).frame(minHeight: 16.9).foregroundStyle(step.state == "waiting" ? Look.muted : Look.ink)
                if done, let detail = step.detail { Text(detail).fleetSmall().foregroundStyle(Look.muted).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 0)
        }
        .type(12.5).padding(.horizontal, 11).padding(.vertical, 7).frame(minHeight: 34).accessibilityElement(children: .combine)
    }

    @ViewBuilder private func result(_ diagnosis: MacFleetWork.Diagnosis) -> some View {
        let problems = diagnosis.steps.filter { $0.state == "problem" }
        let copy = FleetCopyButton("Copy Report", text: MacFleetWork.report(diagnosis, station))
        if let error = diagnosis.error {
            card { Text(error); HStack(spacing: 7) { Button("Try Again") { run() }.buttonStyle(.mac(small: true)); copy } }
        } else if let step = problems.first(where: { ($0.hours ?? 0) > 0 }), let hours = step.hours {
            let days = hours % 24 == 0 ? hours / 24 : nil, length = days.map { $0 == 1 ? "1 day" : "\($0) days" } ?? (hours == 1 ? "1 hour" : "\(hours) hours")
            card {
                Text("\(Text("Running out of space.").bold()) Capture stops when the disk is full. Keeping \(length) of mail here frees about \(FleetStation.roughly(Int64(step.frees ?? 0))). The relay keeps its own copy.")
                HStack(spacing: 7) {
                    Button("Keep \(length.capitalized)") { if let relay = mailbox.relay { Task { await work.keep(hours, on: station.id, relay) } } }.buttonStyle(.mac(primary: true, small: true))
                    copy
                }
            }
        } else if let step = problems.first {
            card {
                Text("\(Text(problems.count == 1 ? "Something needs attention." : "\(problems.count) things need attention.").bold()) \(step.detail ?? "")")
                HStack(spacing: 7) { Button("Check Again") { run() }.buttonStyle(.mac(small: true)); copy }
            }
        } else {
            HStack(spacing: 7) { Text("Everything works").foregroundStyle(Look.green).frame(maxWidth: .infinity, alignment: .leading); copy }
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) { content() }
            .type(12).lineSpacing(1.6).padding(.horizontal, 11).padding(.vertical, 9).frame(maxWidth: .infinity, alignment: .leading)
            .background(Look.base, in: .rect(cornerRadius: 9)).overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(Look.buttonEdge, lineWidth: 0.5) }
            .transition(.offset(y: -8).combined(with: .opacity))
    }
}

// MARK: Relay

private struct LinkButtons: View {
    @Environment(Mailbox.self) private var mailbox
    var body: some View {
        if let relay = mailbox.relay {
            let address = relay.base.absoluteString
            FleetCopyButton("Copy Fleet Address", text: address)
            if mailbox.fleet.status?.webbuildr == true { FleetCopyButton("Copy Link Command", text: "sudo mcatch link --url \(MailTest.quoted(address))") }
        }
    }
}

/// Who reads this fleet's mail, and how to add another device.
private struct FleetRelayPanel: View {
    static let id = "relay"
    @Environment(Mailbox.self) private var mailbox

    var body: some View {
        let status = mailbox.fleet.status, on = mailbox.relayAnswers
        VStack(spacing: 0) {
            PanelTop(symbol: "server.rack", title: "Relay", detail: on ? "Online" : "Not answering\(mailbox.fleet.lastRefresh.map { " since \(FleetStation.moment($0))" } ?? "")", warn: !on)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    FleetFactList(facts: [
                        .init("Address", mailbox.relay?.base.host() ?? FleetStation.dash), .init("Version", status?.version ?? FleetStation.dash),
                        .init("Keeps mail for", status?.retention.map(FleetStation.span) ?? FleetStation.dash)
                    ] + ((status?.expiredUploads ?? 0) > 0 ? [.init("Expired before upload", FleetStation.emails(status?.expiredUploads ?? 0), warn: true)] : []))
                    if let error = mailbox.fleet.error { Text(error).fleetSmall().foregroundStyle(Look.warn).padding(.top, 9) }
                    if !mailbox.pending.isEmpty {
                        HStack {
                            Text("\(mailbox.pending.count == 1 ? "1 device is" : "\(mailbox.pending.count) devices are") waiting for approval").frame(maxWidth: .infinity, alignment: .leading)
                            SettingsLink { Text("Review…") }.buttonStyle(.mac(small: true))
                        }
                        .padding(.top, 12)
                    }
                    let readers = status?.readers ?? []
                    FleetHeading(readers.count == 1 ? "1 reader" : "\(readers.count) readers")
                    RowBox {
                        ForEach(readers) { reader in
                            HStack(spacing: 8) {
                                Text(reader.name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                                Text(seen(reader, status)).fleetSmall().foregroundStyle(Look.muted).fixedSize()
                            }
                        }
                    }
                    Text("Readers can read recent mail and approve devices.").fleetSmall().foregroundStyle(Look.muted).padding(.horizontal, 3).padding(.top, 7)
                    FleetHeading("Link another device")
                    Text("On a new reader, choose Continue with Webbuildr and paste the fleet address if asked.\(status?.webbuildr == true ? " On a Mac or Linux workstation, run the link command and compare its code before you approve." : "")")
                        .fleetSmall().foregroundStyle(Look.muted).padding(.bottom, 8)
                    HStack(spacing: 7) { LinkButtons() }
                }
                .padding(EdgeInsets(top: 12, leading: 13, bottom: 20, trailing: 13)).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func seen(_ reader: StationStatus, _ status: ServiceStatus?) -> String {
        if reader.id == status?.deviceID { return "This Mac" }
        guard let seen = reader.lastSeen.flatMap(Client.date) else { return "Not seen yet" }
        return Date.now.timeIntervalSince(seen) < 120 ? "Active now" : FleetStation.moment(seen)
    }
}
#endif
