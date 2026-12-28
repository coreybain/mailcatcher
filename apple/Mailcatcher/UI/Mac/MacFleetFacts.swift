#if os(macOS)
import Foundation

/// One workstation as the fleet page shows it. Everything comes from what it
/// last told the relay. A fact it never reported stays nil and shows a dash.
struct FleetStation: Identifiable, Equatable, Sendable {
    let facts: StationStatus
    let online: Bool
    var here = false
    var paused = false
    /// False while the relay itself isn't answering, so nothing here is news.
    var reachable = true

    var id: String { facts.id }
    var name: String { facts.name }
    var waiting: Int { facts.pending ?? 0 }
    var seen: Date? { facts.lastSeen.flatMap(Client.date) }
    /// The last report with an empty upload queue. Everything captured before
    /// then has reached the relay.
    var clear: Date? { facts.lastSync.flatMap(Client.date) }

    static func rows(_ status: ServiceStatus?, here: String?, paused: Bool = false, reachable: Bool, now: Date = .now) -> [FleetStation] {
        (status?.workstations ?? []).map { facts in
            let seen = facts.lastSeen.flatMap(Client.date)
            let mine = facts.id == here
            return FleetStation(facts: facts, online: reachable && seen.map { now.timeIntervalSince($0) < 120 } == true,
                                here: mine, paused: mine && paused, reachable: reachable)
        }
    }

    static let dash = "–"
    var version: String { facts.version ?? Self.dash }
    var space: String { facts.diskFree.map(Self.bytes) ?? Self.dash }
    /// The listener's own limit for a warning.
    var lowSpace: Bool { facts.diskFree.map { $0 < 2_000_000_000 } ?? false }
    var today: String { facts.capturedToday.map { $0 == 1 ? "1 email" : "\($0) emails" } ?? Self.dash }

    func runningFor(now: Date = .now) -> String {
        guard reachable else { return "Unknown" }
        guard online else { return seen == nil ? "Not seen yet" : "Offline" }
        guard let start = facts.startedAt.flatMap(Client.date), start.timeIntervalSince1970 > 0 else { return Self.dash }
        return Self.span(now.timeIntervalSince(start))
    }

    var waitingText: String {
        guard let count = facts.pending else { return Self.dash }
        guard count > 0, !online, let seen else { return "\(count)" }
        return "\(count) at \(Self.time(seen))"
    }

    /// The small line under a workstation on the map.
    var summary: String {
        if !reachable { return "Status unknown" }
        if !online { return seen.map { "Last seen \(Self.moment($0))" } ?? "Not seen yet" }
        if paused { return here ? "This Mac, uploads paused" : "Uploads paused" }
        if waiting > 0 { return "Uploading \(Self.emails(waiting))" }
        if clear == nil { return "Connecting" }
        return here ? "This Mac, synced" : "Synced"
    }
    var needsAttention: Bool { reachable && (!online || waiting > 0) }

    static func emails(_ count: Int) -> String { count == 1 ? "1 email" : "\(count) emails" }

    static func bytes(_ count: Int64) -> String {
        var value = Double(count), unit = "bytes"
        for next in ["KB", "MB", "GB", "TB"] where value >= 1000 { value /= 1000; unit = next }
        return value < 10 && unit != "bytes" ? "\(value.formatted(.number.precision(.fractionLength(1)))) \(unit)" : "\(Int(value.rounded())) \(unit)"
    }

    static func roughly(_ count: Int64) -> String { count >= 1_000_000_000 ? "\(Int((Double(count) / 1e9).rounded())) GB" : bytes(count) }

    static func span(_ seconds: TimeInterval) -> String {
        let minutes = Int(max(0, seconds) / 60)
        func say(_ count: Int, _ unit: String) -> String { count == 1 ? "1 \(unit)" : "\(count) \(unit)s" }
        if minutes >= 1440 { return say(minutes / 1440, "day") }
        if minutes >= 60 { return say(minutes / 60, "hour") }
        return say(max(1, minutes), "minute")
    }

    /// "10:37 am", in the Mac's own clock format.
    static func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }

    /// A time today, with the day added when it was earlier.
    static func moment(_ date: Date, now: Date = .now) -> String {
        if Calendar.current.isDate(date, inSameDayAs: now) { return time(date) }
        return "\(date.formatted(.dateTime.day().month(.abbreviated))), \(time(date))"
    }

    static func list(_ names: [String], _ word: String = "and") -> String {
        guard let last = names.last, names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " \(word) " + last
    }
}

struct FleetVersion: Comparable, Sendable {
    let parts: [Int]
    init?(_ text: String?) {
        guard let text else { return nil }
        let numbers = text.drop { $0 == "v" }.prefix { $0 != "-" && $0 != "+" }.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard numbers.count == 3, !numbers.contains(nil) else { return nil }
        parts = numbers.compactMap { $0 }
    }
    static func < (a: FleetVersion, b: FleetVersion) -> Bool { a.parts.lexicographicallyPrecedes(b.parts) }

    /// The newest version anyone here has. Workstations and the app are
    /// released together, so an older workstation has something to install.
    static func newest(app: String?, _ stations: [FleetStation]) -> String? {
        ([app] + stations.map(\.facts.version)).compactMap { $0 }.filter { FleetVersion($0) != nil }.max { FleetVersion($0)! < FleetVersion($1)! }
    }
}

// MARK: Updates

/// Who can be updated, in what order, and why someone can't.
struct UpdateRow: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case ready, busy, offline, unknown
        /// Reports its version, but nobody turned on remote management there.
        case unmanaged
        /// Too old to report anything, so it can't take a command.
        case old
        /// The listener inside this app. It changes when the app does.
        case bundled
        case current
    }
    let station: FleetStation
    let kind: Kind
    var id: String { station.id }
    var updatable: Bool { kind == .ready || kind == .busy }

    var reason: String {
        switch kind {
        case .ready: "Ready"
        case .busy: "Waits for its test run to finish"
        case .offline: "Offline. Update it when it’s back"
        case .unknown: "The relay isn’t answering"
        case .unmanaged: "Turn on updates there with \(Self.enable)"
        case .old: "Too old to update from here. Run \(Self.update) there"
        case .bundled: "Updates with this app"
        case .current: "Already on \(station.version)"
        }
    }
    /// What to run on that workstation, when that's what it takes.
    var command: String? { kind == .unmanaged ? Self.enable : kind == .old ? Self.update : nil }

    static let enable = "sudo mcatch service enable-management"
    static let update = "sudo mcatch service update"

    /// The one place that decides the order: ready workstations by name, then
    /// ones that are busy or that this app depends on, then the ones that need
    /// something first, then the ones that are done.
    static func plan(_ stations: [FleetStation], target: String?, busy: Set<String> = [], bundled: String? = nil) -> [UpdateRow] {
        let goal = FleetVersion(target)
        let rows = stations.map { station -> UpdateRow in
            let version = FleetVersion(station.facts.version)
            let kind: Kind = if let version, let goal, version >= goal { .current }
                else if !station.reachable { .unknown }
                else if station.id == bundled { .bundled }
                else if !station.online { .offline }
                else if version == nil { .old }
                else if station.facts.managed != true { .unmanaged }
                else if busy.contains(station.id) { .busy }
                else { .ready }
            return UpdateRow(station: station, kind: kind)
        }
        func rank(_ row: UpdateRow) -> Int {
            switch row.kind {
            case .ready: row.station.here ? 1 : 0
            case .busy: 1
            case .current: 3
            default: 2
            }
        }
        return rows.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }
}

/// Updates workstations one at a time. The relay and the listener decide what
/// happened. This only decides who is next and when to stop.
@MainActor @Observable
final class UpdateRun {
    enum Phase: Equatable, Sendable { case next, command(String), skipped }
    struct Progress: Equatable, Sendable {
        var phase: Phase = .next
        var percent: Int?
        var from: String?
        var to: String?
        var detail = ""
        /// Nothing more will arrive for this one.
        var settled = false
        var state: String { if case .command(let state) = phase { state } else { "" } }
        var succeeded: Bool { state == "done" }
        var retry: Bool { settled && ["restored", "failed", "lost"].contains(state) }
    }
    struct Item: Equatable { let id: String; let name: String }
    struct Service {
        var send: @MainActor (String) async throws -> FleetCommand
        var poll: @MainActor (FleetCommand) async throws -> FleetCommand
        var pause: @MainActor () async throws -> Void
        /// Reads the fleet again after each workstation.
        var changed: @MainActor () async -> Void = {}
        /// The last line, when everyone in the queue was updated.
        var ending: @MainActor () -> String = { "Done." }
        /// How many polls in a row can go unanswered. About ten minutes.
        var patience = 600
    }

    private(set) var progress: [String: Progress] = [:]
    /// The order at the start, so rows stay put while their versions change.
    private(set) var order: [String] = []
    private(set) var running = false
    private(set) var stopping = false
    private(set) var summary: String?

    func stop() { if running { stopping = true } }
    func reset() { if !running { progress = [:]; order = []; summary = nil; stopping = false } }

    func arrange(_ rows: [UpdateRow]) -> [UpdateRow] {
        guard !order.isEmpty else { return rows }
        let place = Dictionary(order.enumerated().map { ($1, $0) }) { a, _ in a }
        return rows.enumerated().sorted { (place[$0.element.id] ?? .max, $0.offset) < (place[$1.element.id] ?? .max, $1.offset) }.map(\.element)
    }

    func start(_ items: [Item], _ service: Service) async {
        guard !running, !items.isEmpty else { return }
        running = true; stopping = false; summary = nil
        if order.isEmpty { order = items.map(\.id) }
        for item in items { progress[item.id] = Progress() }
        defer { running = false; stopping = false }
        for (index, item) in items.enumerated() {
            if stopping { return skip(items[index...], "Stopped.") }
            guard await update(item, service) else {
                return skip(items[(index + 1)...], "Stopped after \(item.name).")
            }
            await service.changed()
        }
        summary = service.ending()
    }

    private func skip(_ rest: ArraySlice<Item>, _ start: String) {
        for item in rest { progress[item.id]?.phase = .skipped; progress[item.id]?.settled = true }
        guard !rest.isEmpty else { summary = start; return }
        summary = "\(start) \(FleetStation.list(rest.map(\.name))) \(rest.count == 1 ? "wasn’t" : "weren’t") changed."
    }

    private func update(_ item: Item, _ service: Service) async -> Bool {
        do {
            progress[item.id]?.phase = .command("queued")
            var command = try await service.send(item.id)
            var silent = 0
            while true {
                show(command, for: item.id)
                if command.finished { break }
                try await service.pause()
                do {
                    command = try await service.poll(command)
                    // A lost workstation can still come back and say what happened.
                    silent = command.state == "lost" ? silent + 1 : 0
                } catch let error as URLError where error.code != .cancelled { silent += 1 }
                if silent >= service.patience { break }
            }
            progress[item.id]?.settled = true
            if !command.finished { progress[item.id]?.phase = .command("lost") }
            return command.state == "done"
        } catch {
            progress[item.id] = Progress(phase: .command("failed"), detail: error.localizedDescription, settled: true)
            return false
        }
    }

    private func show(_ command: FleetCommand, for id: String) {
        progress[id] = Progress(phase: .command(command.state), percent: command.state == "downloading" ? command.percent ?? 0 : nil,
                                from: command.from, to: command.to, detail: command.detail ?? "")
    }

    nonisolated static func text(_ progress: Progress, waiting: String) -> String {
        let old = progress.from ?? "the old version"
        switch progress.phase {
        case .next: return waiting
        case .skipped: return "Not started"
        case .command(let state):
            switch state {
            case "queued": return "Starting"
            case "waiting": return progress.detail.isEmpty ? "Waits for its test run to finish" : progress.detail
            case "downloading": return "Downloading"
            case "verifying": return "Checking the signature"
            case "restarting": return "Restarting the listener"
            case "checking": return "Waiting for it to answer"
            case "done": return "Updated and answering"
            case "restoring": return progress.detail.isEmpty ? "Port 1025 didn’t answer. Restoring \(old)" : progress.detail
            case "restored": return "Back on \(old) and answering"
            case "lost": return "Not answering. Can’t confirm its version yet"
            case "failed": return progress.detail.isEmpty ? "The update didn’t finish" : progress.detail
            default: return "Working"
            }
        }
    }

    /// The last line, once everyone in the queue is done.
    nonisolated static func finished(_ rows: [UpdateRow], target: String) -> String {
        let left = rows.filter { $0.kind != .current }
        guard let first = left.first else {
            switch rows.count {
            case 1: return "\(rows[0].station.name) is on \(target)."
            case 2: return "Both workstations are on \(target)."
            default: return "All \(rows.count.formatted(.number.locale(.init(identifier: "en")).precision(.integerLength(1...)))) workstations are on \(target).".spellingCount(rows.count)
            }
        }
        let versions = Set(left.map(\.station.version))
        if left.allSatisfy({ $0.kind == .offline }), versions.count == 1, first.station.facts.version != nil {
            return "Done. \(left.count == 1 ? first.station.name + " is offline and" : "Offline workstations are") still on \(first.station.version)."
        }
        return "Done. \(FleetStation.list(left.map(\.station.name))) still \(left.count == 1 ? "needs" : "need") an update."
    }
}

private extension String {
    func spellingCount(_ count: Int) -> String {
        guard count < 10 else { return self }
        let words = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]
        return replacingOccurrences(of: "All \(count) ", with: "All \(words[count]) ")
    }
}

// MARK: Offline alerts

/// Something to tell the person about one workstation. Holds no mail content.
struct StationAlert: Equatable, Sendable {
    enum Kind: String, Sendable { case silent, queue, back, found }
    let station: String
    let kind: Kind
    let title: String
    let body: String
    /// The email a finished search found, opened by its own ID.
    var message: String?

    var identifier: String { "station.\(kind.rawValue).\(station)" }
    var userInfo: [String: String] {
        var info = ["workstation": station, "workstationAlert": kind.rawValue]
        info["workstationMessage"] = message
        return info
    }
}

/// Where a tapped workstation alert leads.
struct StationTap: Equatable, Sendable {
    let id = UUID()
    let station: String
    var message: String?

    init?(userInfo: [AnyHashable: Any]) {
        func value(_ key: String) -> String? {
            guard let text = userInfo[key] as? String, !text.isEmpty, text.utf8.count <= 256, !text.contains("/"),
                  !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
            return text
        }
        guard userInfo["workstationAlert"] != nil, let station = value("workstation") else { return nil }
        self.station = station
        message = value("workstationMessage")
    }
}

/// One alert per outage. An outage is known by the last time a workstation
/// reported, so a restart of the app or the relay doesn't repeat it.
struct OutageTracker: Codable, Equatable, Sendable {
    private(set) var alerted: [String: String] = [:]
    private(set) var queued: Set<String> = []
    /// Not saved. The relay's silence isn't the workstations' fault, so their
    /// clocks start when it answers again.
    private var answering: Date?
    private enum CodingKeys: String, CodingKey { case alerted, queued }

    static let queueLimit = 25
    /// Older than this is not news when the app opens.
    static let stale: TimeInterval = 86_400

    mutating func relayLost() { answering = nil }

    mutating func check(_ stations: [FleetStation], now: Date = .now, settings: (String) -> StationAlerts) -> [StationAlert] {
        let since = answering ?? now
        answering = since
        var alerts = [StationAlert]()
        let known = Set(stations.map(\.id))
        alerted = alerted.filter { known.contains($0.key) }
        queued.formIntersection(known)
        for station in stations {
            let choice = settings(station.id), waiting = station.waiting
            if waiting == 0 { queued.remove(station.id) }
            guard !station.paused, let raw = station.facts.lastSeen, let seen = station.seen else { continue }
            let silent = now.timeIntervalSince(max(seen, since)) >= Double(choice.minutes) * 60
            if silent, alerted[station.id] != raw, now.timeIntervalSince(seen) < Self.stale {
                alerted[station.id] = raw
                queued.insert(station.id)
                let tail = waiting > 0 ? ", with \(FleetStation.emails(waiting)) waiting to upload" : ""
                alerts.append(StationAlert(station: station.id, kind: .silent, title: "\(station.name) stopped reporting",
                                           body: "Last seen \(FleetStation.moment(seen, now: now))\(tail)."))
            } else if !silent, choice.queue, waiting > Self.queueLimit, queued.insert(station.id).inserted {
                alerts.append(StationAlert(station: station.id, kind: .queue, title: "\(station.name) has \(waiting) emails waiting",
                                           body: "They haven’t reached the relay. It last reported at \(FleetStation.moment(seen, now: now))."))
            }
        }
        return alerts
    }
}
#endif
