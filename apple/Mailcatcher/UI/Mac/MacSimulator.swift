#if os(macOS)
import SwiftUI

struct MacSimulatorPop: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacState.self) private var state
    private var simulator: DeliverySimulator { MacFleetWork.shared.simulator }

    var body: some View {
        let smtp = mailbox.smtpSettings, able = mailbox.listening && mailbox.nearby.status?.supports("simulate") == true
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                StatusDot(state: mailbox.listening ? .on : .off)
                if mailbox.listening, let smtp { Text("\(Text("Port \(String(smtp.port))").bold()) \(Text("All your mail, always normal").foregroundStyle(Look.muted))") }
                else { Text("Not listening on this Mac").bold() }
            }
            .frame(minHeight: 17.5).padding(.bottom, 11)
            if let current = simulator.current { RunningSimulation(simulation: current) }
            else if able { choices }
            else { unavailable }
            footer(able, smtp)
        }
        .padding(14).frame(width: 404)
        .onAppear { simulator.open = true }.onDisappear { simulator.open = false }
        .task { if let local = mailbox.local { await simulator.resume(local) } }
    }

    @ViewBuilder private var choices: some View {
        @Bindable var simulator = simulator
        Text("Simulate delivery problems").type(14, .bold, tracking: -0.15).frame(minHeight: 18.9).padding(.bottom, 3).accessibilityAddTraits(.isHeader)
        Text("Uses a temporary port, \(String(DeliverySimulator.usualPort)). Point one app at it.").fleetSmall().foregroundStyle(Look.muted).padding(.bottom, 9)
        RowBox {
            ForEach(DeliverySimulator.Scenario.allCases) { item in
                Toggle(isOn: Binding { simulator.scenario == item } set: { if $0 { simulator.scenario = item } }) {
                    HStack(spacing: 10) {
                        Text(item.title).frame(maxWidth: .infinity, alignment: .leading)
                        Text(item.hint).fleetSmall().foregroundStyle(Look.muted).fixedSize()
                    }
                    .frame(minHeight: 17.5)
                }
                .toggleStyle(FleetCheck(round: true))
            }
        }
        Group {
            if simulator.scenario == .recipient {
                HStack(spacing: 5) {
                    Text("Rejects")
                    Group {
                        if state.privacy { SecureField("the first recipient", text: $simulator.recipient) } else { TextField("the first recipient", text: $simulator.recipient) }
                    }
                    .textFieldStyle(.plain).font(.system(size: 11.5)).padding(.horizontal, 6).frame(width: 156, height: 20)
                    .background(Look.base, in: .rect(cornerRadius: 5)).overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(Look.buttonEdge) }
                    .accessibilityLabel("Recipient to reject")
                    Text(simulator.scenario.end)
                }
            } else { Text(simulator.scenario.end) }
        }
        .fleetSmall().foregroundStyle(Look.muted).padding(.horizontal, 2).padding(.top, 9)
        if let problem = simulator.problem { Text(problem).fleetSmall().foregroundStyle(Look.warn).padding(.horizontal, 2).padding(.top, 6) }
    }

    @ViewBuilder private var unavailable: some View {
        Text("Simulate delivery problems").type(14, .bold, tracking: -0.15).frame(minHeight: 18.9).padding(.bottom, 3)
        Text(mailbox.listening ? "Update the listener on this Mac to simulate delivery problems. Its version is too old." :
             "This Mac has no local listener, so there’s nowhere to open a test port. Start one in Settings, This Mac.")
            .fleetSmall().foregroundStyle(Look.muted).fixedSize(horizontal: false, vertical: true)
    }

    private func footer(_ able: Bool, _ smtp: FleetSMTP?) -> some View {
        HStack(spacing: 8) {
            if let current = simulator.current { FleetCopyButton("Copy SMTP Settings", small: false, text: FleetSMTP(host: current.smtpHost, port: current.smtpPort).text) }
            else if able { FleetCopyButton("Copy SMTP Settings", small: false, text: FleetSMTP(host: smtp?.host ?? "127.0.0.1", port: DeliverySimulator.usualPort).text) }
            Spacer(minLength: 0)
            if simulator.current == nil, able {
                Button("Start") { if let local = mailbox.local { Task { await simulator.start(local) } } }
                    .buttonStyle(.mac(primary: true)).keyboardShortcut(.defaultAction).disabled(simulator.busy)
            } else {
                if !mailbox.listening { SettingsLink { Text("Open Settings…") }.buttonStyle(.mac) }
                Button("Close") { state.pop = nil }.buttonStyle(.mac).keyboardShortcut(.cancelAction)
            }
        }
        .padding(.top, 12)
    }
}

private struct RunningSimulation: View {
    @Environment(MacState.self) private var state
    let simulation: Simulation
    private var simulator: DeliverySimulator { MacFleetWork.shared.simulator }

    var body: some View {
        let log = simulation.log ?? [], over = simulation.expiresAt == .distantPast
        Text("Port \(String(simulation.smtpPort))").type(14, .bold, tracking: -0.15).frame(minHeight: 18.9).padding(.bottom, 3).accessibilityAddTraits(.isHeader)
        Text(explanation(over)).fleetSmall().foregroundStyle(Look.muted).padding(.bottom, 9)
        RowBox {
            HStack(spacing: 10) {
                Image(systemName: simulation.finished ? "checkmark" : "bolt").font(.system(size: 14)).foregroundStyle(simulation.finished ? Look.green : Look.warn).frame(width: 17)
                VStack(alignment: .leading, spacing: 0) {
                    Text(simulation.finished ? "Finished" : DeliverySimulator.Scenario(rawValue: simulation.scenario)?.title ?? "Running").fontWeight(.bold).frame(minHeight: 17.5)
                    if simulation.finished { Text(DeliverySimulator.summary(log).isEmpty ? "No emails arrived" : DeliverySimulator.summary(log)).fleetSmall().foregroundStyle(Look.muted) }
                    else {
                        TimelineView(.periodic(from: .now, by: 1)) { clock in
                            Text("\(simulation.left) left, or \(remaining(clock.date)) remaining").fleetSmall().monospacedDigit().foregroundStyle(Look.muted)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button(simulation.finished ? "Run Again" : "Stop") { Task { await simulator.end() } }.buttonStyle(.mac(small: true))
            }
        }
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if log.isEmpty { Text("Waiting for your app to connect").foregroundStyle(Look.muted).frame(height: 19) }
                ForEach(Array(log.enumerated()), id: \.offset) { _, event in
                    HStack(spacing: 0) {
                        Text(Self.clock.string(from: event.at) + "  ")
                        // Only this line carries an address.
                        if event.text.hasPrefix("To ") { Text("To "); Masked(String(event.text.dropFirst(3))) } else { Text(event.text) }
                    }
                    .foregroundStyle(color(event)).lineLimit(1).frame(height: 19)
                }
            }
            .font(.system(size: 11.5, design: .monospaced)).padding(.horizontal, 10).padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 118, alignment: .bottomLeading).textSelection(.enabled)
        }
        .defaultScrollAnchor(.bottom).scrollIndicators(.never).frame(height: 118)
        .background(Look.base, in: .rect(cornerRadius: 8)).overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Look.buttonEdge, lineWidth: 0.5) }
        .padding(.top, 10)
    }

    private static let clock = { let style = DateFormatter(); style.locale = Locale(identifier: "en_US_POSIX"); style.dateFormat = "HH:mm:ss"; return style }()

    private func explanation(_ over: Bool) -> String {
        if over { return "This port is closed. Point your app back at the usual one." }
        if simulation.finished { return "Back to normal. New emails are accepted." }
        if simulation.smtpPort != DeliverySimulator.usualPort { return "Port \(DeliverySimulator.usualPort) was busy, so copy the settings again. Only this port is affected." }
        return "Only apps using this port are affected."
    }

    private func remaining(_ now: Date) -> String {
        let left = max(0, Int(simulation.expiresAt.timeIntervalSince(now)))
        return "\(left / 60):" + String(format: "%02d", left % 60)
    }

    private func color(_ event: Simulation.Event) -> Color {
        switch event.kind {
        case "rejected": Look.warn
        case "accepted": Look.green
        default: event.text.hasPrefix("Holding") ? Look.warn : Look.muted
        }
    }
}
#endif
