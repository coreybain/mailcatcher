#if os(macOS)
import SwiftUI
import UserNotifications

/// Small notes this Mac keeps between launches. Never mail. Test scenes share
/// the real app's preferences, so they keep nothing and notify nobody.
enum FleetStore {
    static var defaults: UserDefaults? {
        #if DEBUG
        if ProcessInfo.processInfo.environment["MAILCATCHER_SCENE_DATA"] != nil { return nil }
        #endif
        return .standard
    }
}

/// Watches the fleet while the app runs, with or without a window. Tells the
/// person once when a workstation goes quiet, and when a search they left
/// open has its answer.
@MainActor @Observable
final class FleetWatch {
    static let shared = FleetWatch()

    struct Search: Equatable, Identifiable {
        let id = UUID()
        let trace: TraceSearch
        /// Mail each workstation was holding when the search began.
        let held: [String: Int]
        let stations: [String]
    }

    /// Set when someone taps a workstation alert.
    private(set) var tap: StationTap?
    private(set) var searches: [Search] = []
    /// When this Mac first saw each email on the relay, for as long as it has
    /// been watching without a gap.
    private(set) var arrivals: [String: Date] = [:]
    /// Notifications are turned off for Mailcatcher in System Settings.
    private(set) var muted = false

    @ObservationIgnored private var tracker: OutageTracker
    @ObservationIgnored private var known = Set<String>()
    @ObservationIgnored private var lastRead: Date?
    @ObservationIgnored private var source: Client?
    private static let key = "Mailcatcher.outages"
    init() {
        let saved = FleetStore.defaults?.data(forKey: Self.key)
        tracker = saved.flatMap { try? JSONDecoder().decode(OutageTracker.self, from: $0) } ?? OutageTracker()
    }

    /// Call after every fleet refresh, successful or not.
    func observe(_ mailbox: Mailbox, _ personal: MacPersonal, now: Date = .now) {
        if mailbox.relay != source {
            source = mailbox.relay
            known = []; arrivals = [:]; lastRead = nil; searches = []; finished = []
            FleetThumbnails.shared.clear()
        }
        guard mailbox.relay != nil else { return }
        // One relay outage is the relay's problem, not one per workstation.
        guard mailbox.relayAnswers, let read = mailbox.fleet.lastRefresh else { tracker.relayLost(); return }
        guard read != lastRead else { return }
        record(mailbox, at: read)
        let before = tracker
        let alerts = tracker.check(mailbox.fleetStations, now: now) { personal.alerts(for: $0) }
        if tracker != before { FleetStore.defaults?.set(try? JSONEncoder().encode(tracker), forKey: Self.key) }
        for alert in alerts { post(alert) }
        settle(mailbox, now)
    }

    private func record(_ mailbox: Mailbox, at read: Date) {
        let ids = Set(mailbox.fleet.messages.map(\.id))
        // After a gap, such as sleep, nobody knows when an email arrived.
        if let lastRead, read.timeIntervalSince(lastRead) < 45 {
            let here = Set(mailbox.nearby.messages.map(\.id))
            for id in ids.subtracting(known).subtracting(here) { arrivals[id] = read }
        }
        known = ids
        arrivals = arrivals.filter { ids.contains($0.key) }
        lastRead = read
    }

    // MARK: Searches

    func search(for trace: TraceSearch) -> Search? { searches.first { $0.trace == trace } }

    func wait(for trace: TraceSearch, _ stations: [FleetStation]) {
        guard search(for: trace) == nil else { return }
        searches.append(Search(trace: trace, held: Dictionary(uniqueKeysWithValues: stations.map { ($0.id, max(1, $0.waiting)) }), stations: stations.map(\.name)))
        Task { await authorize() }
    }

    private func settle(_ mailbox: Mailbox, _ now: Date) {
        for search in searches {
            let report = TraceReport.look(search.trace, .init(mailbox, held: search.held), now: now)
            let first = mailbox.fleetStations.first { search.held[$0.id] != nil }
            let names = FleetStation.list(search.stations)
            switch report.outcome {
            case .found(let id):
                post(StationAlert(station: first?.id ?? "relay", kind: .found, title: "Found your missing email", body: report.detail, message: id))
            case .nowhere, .trashed:
                let title = search.stations.isEmpty ? "The relay is back" : "\(names) \(search.stations.count == 1 ? "is" : "are") back"
                post(StationAlert(station: first?.id ?? "relay", kind: .back, title: title, body: "Everything has uploaded. None of it matches your search."))
            case .looking, .unsure: continue
            }
            finished.append(search)
            if finished.count > 8 { finished.removeFirst() }
            searches.removeAll { $0.id == search.id }
        }
    }
    /// Searches that ended, so an open panel can still tell the whole story.
    private(set) var finished: [Search] = []

    // MARK: Notifications

    /// Asks once. macOS remembers the answer.
    func authorize() async {
        guard FleetStore.defaults != nil else { return }
        let center = UNUserNotificationCenter.current()
        if await center.notificationSettings().authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
        muted = await center.notificationSettings().authorizationStatus == .denied
    }

    private func post(_ alert: StationAlert) {
        guard FleetStore.defaults != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.body
        content.sound = .default
        content.userInfo = alert.userInfo
        let request = UNNotificationRequest(identifier: alert.identifier, content: content, trigger: nil)
        Task {
            await authorize()
            try? await UNUserNotificationCenter.current().add(request)
        }
    }

    /// From the app's notification delegate.
    func open(_ next: StationTap) { tap = next }

    /// Shows what a tapped alert was about.
    func show(_ tap: StationTap, in state: MacState, _ mailbox: Mailbox) {
        if let id = tap.message {
            state.show(.inbox)
            state.open(id)
            // Right after launch the inbox is still empty, which says nothing.
            if !mailbox.messages.isEmpty, !mailbox.messages.contains(where: { $0.id == id }) { state.say("This email has expired") }
        } else {
            state.go(.fleet)
            state.station = tap.station
        }
        if self.tap == tap { self.tap = nil }
    }
}

extension Scene {
    /// Keeps watching after the window closes, and brings it back for an alert.
    @MainActor func watchFleet(_ mailbox: Mailbox, _ model: MacModel, reveal: @escaping @MainActor () -> Void) -> some Scene {
        let watch = FleetWatch.shared
        return onChange(of: FleetBeat(read: mailbox.fleet.lastRefresh, answers: mailbox.relayAnswers)) { watch.observe(mailbox, model.personal) }
            .onChange(of: watch.tap, initial: true) {
                guard let tap = watch.tap else { return }
                reveal()
                watch.show(tap, in: model.state, mailbox)
            }
    }
}

private struct FleetBeat: Equatable { let read: Date?; let answers: Bool }

extension TraceReport.Evidence {
    @MainActor init(_ mailbox: Mailbox, held: [String: Int] = [:]) {
        let messages = mailbox.everyMessage
        // The services return their newest 500. Beyond that nobody has looked.
        let full = max(mailbox.nearby.messages.count, mailbox.fleet.messages.count) >= 500
        let alias = mailbox.stationAlias
        self.init(stations: mailbox.fleetStations, messages: messages, uploaded: Set(mailbox.fleet.messages.map(\.id)), trashed: mailbox.trashedIDs,
                  listenerRead: mailbox.nearby.error == nil ? mailbox.nearby.lastRefresh : nil,
                  relayAnswers: mailbox.relay == nil ? nil : mailbox.relayAnswers, oldest: full ? messages.last?.capturedAt : nil,
                  arrivals: FleetWatch.shared.arrivals, held: held,
                  smtp: mailbox.smtpSettings.map { "\($0.host) on port \($0.port)" } ?? "127.0.0.1 on port 1025",
                  simulator: MacFleetWork.shared.simulator.current?.smtpPort,
                  title: { name in alias?.local == name ? alias?.fleet ?? name : name })
    }
}
#endif
