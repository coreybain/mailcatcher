#if os(macOS)
import SwiftUI

extension Mailbox {
    /// The fleet as last reported. Without a relay it's only this Mac.
    var fleetStations: [FleetStation] {
        guard relay != nil else { return thisMac.map { [$0] } ?? [] }
        return FleetStation.rows(fleet.status, here: localUploader?.id, paused: nearby.status?.relayState == "paused", reachable: relayAnswers)
    }
    var relayAnswers: Bool { fleet.error == nil && fleet.status != nil }

    private var thisMac: FleetStation? {
        guard let status = nearby.status else { return nil }
        let now = Date.now.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        let facts = StationStatus(id: "this-mac", name: status.name, pending: nil, expiredUploads: nil, lastSeen: now, lastSync: now,
                                  version: status.version, retentionSeconds: status.retentionSeconds)
        return FleetStation(facts: facts, online: listening, here: true)
    }

    var smtpSettings: FleetSMTP? { FleetSMTP(nearby.status?.smtp) }

    /// Everything the services hold, with mail in Trash. Projects are the ones
    /// the inbox shows.
    var everyMessage: [Message] {
        let shown = Dictionary(messages.map { ($0.id, $0) }) { a, _ in a }
        var all = [String: Message]()
        for message in nearby.messages + fleet.messages { all[message.id] = shown[message.id] ?? message }
        return all.values.sorted { ($0.capturedAt, $0.id) > ($1.capturedAt, $1.id) }
    }
}

/// Work on the fleet that goes on after its panel closes: an update, a
/// diagnosis, a delivery simulation. One of each, for the whole app.
@MainActor @Observable
final class MacFleetWork {
    static let shared = MacFleetWork()
    let update = UpdateRun()
    let simulator = DeliverySimulator()
    private(set) var diagnosis: Diagnosis?

    /// Which journey, run and step the Journeys page shows.
    struct JourneyFocus: Equatable { var key: String?; var run: String?; var step: Int?; var cell: String? }
    var journey = JourneyFocus()

    struct Diagnosis: Equatable {
        let station: String
        var steps: [FleetCommand.Step]
        var running = true
        var error: String?
        var note: String?
    }

    static let names = ["smtp", "capture", "space", "upload", "clock"]

    func diagnose(_ station: String, _ client: Client) async {
        guard diagnosis?.running != true else { return }
        let fresh = Self.names.enumerated().map { FleetCommand.Step(name: $1, state: $0 == 0 ? "running" : "waiting") }
        let note = diagnosis?.station == station ? diagnosis?.note : nil
        diagnosis = Diagnosis(station: station, steps: fresh, note: note)
        await follow { try await client.command(station, kind: "diagnose") } poll: { try await client.commandProgress($0) }
    }

    /// Keeps less mail there, then checks everything again.
    func keep(_ hours: Int, on station: String, _ client: Client) async {
        guard var now = diagnosis, !now.running, now.station == station else { return }
        let old = now
        now.running = true; now.error = nil
        now.steps = now.steps.enumerated().map { index, step in
            index < 2 ? step : FleetCommand.Step(name: step.name, state: index == 2 ? "running" : "waiting")
        }
        diagnosis = now
        await follow { try await client.command(station, kind: "retention", hours: hours) } poll: { try await client.commandProgress($0) }
        guard diagnosis?.station == station else { return }
        if let error = diagnosis?.error {
            var failed = old
            failed.error = error
            diagnosis = failed
            return
        }
        await diagnose(station, client)
    }

    func closeDiagnosis() { if diagnosis?.running != true { diagnosis = nil } }

    private func follow(_ send: () async throws -> FleetCommand, poll: (FleetCommand) async throws -> FleetCommand) async {
        guard let station = diagnosis?.station else { return }
        do {
            var command = try await send(), silent = 0
            while true {
                guard diagnosis?.station == station else { return }
                if let steps = command.steps, !steps.isEmpty { diagnosis?.steps = steps }
                if command.finished { break }
                try await Task.sleep(for: .milliseconds(400))
                do { command = try await poll(command); silent = 0 }
                catch let error as URLError where error.code != .cancelled { silent += 1; if silent > 75 { throw error } }
            }
            if command.state != "done" { diagnosis?.error = command.detail ?? "The check didn’t finish." }
            else if command.kind == "retention" { diagnosis?.note = command.detail }
        } catch { diagnosis?.error = error.localizedDescription }
        diagnosis?.running = false
    }

    /// What to paste into a bug report. Holds no mail.
    static func report(_ diagnosis: Diagnosis, _ station: FleetStation) -> String {
        let lines = diagnosis.steps.map { "\($0.state == "ok" ? "OK" : $0.state == "problem" ? "Problem" : "Not checked"): \(DiagnosticsBox.title($0.name))\($0.detail.map { ". " + $0 } ?? "")" }
        return ("Mailcatcher diagnostics for \(station.name), \(Date.now.formatted(date: .abbreviated, time: .shortened))\nVersion \(station.version)\n"
                + lines.joined(separator: "\n") + "\n")
    }
}

/// A temporary port on this Mac that answers badly on purpose.
@MainActor @Observable
final class DeliverySimulator {
    enum Scenario: String, CaseIterable, Identifiable {
        case reject, delay, recipient, drop
        var id: String { rawValue }
        var title: String {
            switch self {
            case .reject: "Reject the next 3 emails"
            case .delay: "Wait 10 seconds before accepting"
            case .recipient: "Reject one recipient"
            case .drop: "Drop the connection"
            }
        }
        var hint: String {
            switch self {
            case .reject: "451, try again later"
            case .delay: "Tests your timeout"
            case .recipient: "550, no such mailbox"
            case .drop: "421, closing"
            }
        }
        var end: String {
            switch self {
            case .reject: "Stops after 3 emails or 10 minutes."
            case .delay: "Stops after 1 email or 10 minutes."
            case .recipient: "once, or stops after 10 minutes."
            case .drop: "Stops after 1 connection or 10 minutes."
            }
        }
    }

    /// The service prefers this port and says so when it had to use another.
    static let usualPort = 1031

    var scenario = Scenario.reject
    var recipient = ""
    private(set) var current: Simulation?
    private(set) var busy = false
    var problem: String?
    @ObservationIgnored private var client: Client?
    @ObservationIgnored private var watching: Task<Void, Never>?
    /// The card is open, so its log should feel live.
    @ObservationIgnored var open = false

    /// For the sidebar: the port while a scenario is still going.
    var activePort: Int? { current.flatMap { $0.finished ? nil : $0.smtpPort } }

    func start(_ client: Client) async {
        guard !busy else { return }
        busy = true; problem = nil
        defer { busy = false }
        do {
            let started = try await client.simulate(scenario.rawValue, recipient: scenario == .recipient ? recipient.trimmingCharacters(in: .whitespaces) : "")
            follow(started, client)
        } catch {
            // One left running by an earlier launch of the app.
            await resume(client)
            if current == nil { problem = error.localizedDescription }
        }
    }

    /// Picks up a simulation that was running when the app last quit.
    func resume(_ client: Client) async {
        guard current == nil, let id = FleetStore.defaults?.string(forKey: Self.key) else { return }
        if let old = try? await client.simulation(id), current == nil { follow(old, client) }
        else { FleetStore.defaults?.removeObject(forKey: Self.key) }
    }
    private static let key = "mac.simulation"

    private func follow(_ simulation: Simulation, _ client: Client) {
        self.client = client
        current = simulation
        scenario = Scenario(rawValue: simulation.scenario) ?? scenario
        FleetStore.defaults?.set(simulation.id, forKey: Self.key)
        watch(simulation.id, client)
    }

    /// Closes the port and goes back to the choices.
    func end() async {
        watching?.cancel()
        let old = current, client = client
        current = nil
        FleetStore.defaults?.removeObject(forKey: Self.key)
        if let old, let client { try? await client.endSimulation(old.id) }
    }

    private func watch(_ id: String, _ client: Client) {
        watching?.cancel()
        watching = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(self?.open == true ? 400 : 2500))
                guard let self, !Task.isCancelled, current?.id == id else { return }
                do { current = try await client.simulation(id) }
                catch is CancellationError { return }
                catch is URLError { if Date.now > (current?.expiresAt ?? .distantPast) { expire(); return } }
                catch { expire(); return }
            }
        }
    }

    /// The service forgets a simulation after ten minutes. Keep its log to read.
    private func expire() {
        guard let old = current else { return }
        current = Simulation(id: old.id, scenario: old.scenario, smtpHost: old.smtpHost, smtpPort: old.smtpPort, left: old.left, finished: true, expiresAt: .distantPast, log: old.log)
    }

    static func summary(_ log: [Simulation.Event]) -> String {
        let dropped = log.filter { $0.text.hasPrefix("421") }.count, rejected = log.filter { $0.kind == "rejected" }.count - dropped
        let accepted = log.filter { $0.kind == "accepted" }.count
        return [(rejected, "rejected"), (dropped, "dropped"), (accepted, "accepted")].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: ", ")
    }
}
#endif
