import Foundation
import Testing
@testable import MailcatcherCore

@Test func newMailUsesEachSourceBaselineAndDeduplicatesMirrorsAndEdits() throws {
    let first = try sample("first", [])
    let new = try sample("fresh", ["checkout"])
    let edited = try sample("fresh", ["changed"])
    let now = first.capturedAt
    var tracker = ArrivalTracker(now: now.addingTimeInterval(-1))
    #expect(tracker.arrivals(in: [first], from: .listener, enabled: true, pushActive: false, now: now).isEmpty)
    #expect(tracker.arrivals(in: [first], from: .relay, enabled: true, pushActive: false, now: now).isEmpty)
    let arrival = tracker.arrivals(in: [new, first], from: .listener, enabled: true, pushActive: false, now: now)
    #expect(arrival == [Arrival(id: new.id, watched: false)])
    #expect(tracker.arrivals(in: [new], from: .relay, enabled: true, pushActive: false, now: now).isEmpty)
    #expect(tracker.arrivals(in: [edited], from: .listener, enabled: true, pushActive: false, now: now).isEmpty)
    #expect(tracker.arrivals(in: [edited], from: .relay, enabled: true, pushActive: false, now: now).isEmpty)
}

@Test func oldUploadsAndForegroundBacklogAreQuiet() throws {
    let stale = try sample("stale", [])
    let now = stale.capturedAt
    var tracker = ArrivalTracker(now: now.addingTimeInterval(-30))
    _ = tracker.arrivals(in: [], from: .relay, enabled: true, pushActive: false, now: now)
    #expect(tracker.arrivals(in: [stale], from: .relay, enabled: true, pushActive: false, now: now.addingTimeInterval(350)).isEmpty)
    tracker.resume(now: now.addingTimeInterval(1))
    #expect(tracker.arrivals(in: [stale], from: .relay, enabled: true, pushActive: false, now: now.addingTimeInterval(2)).isEmpty)
}

@Test func watchedRunsNotifyOnceAndNeverDoubleUpWithPushOrArrival() throws {
    let issue = try sample("warning", [], finding: "link.localhost", severity: "warning")
    let another = try sample("warning2", [], finding: "link.localhost", severity: "warning")
    let now = issue.capturedAt
    for (enabled, pushActive) in [(false, false), (true, false), (true, true)] {
        var tracker = ArrivalTracker(now: now)
        _ = tracker.arrivals(in: [], from: .relay, enabled: enabled, pushActive: pushActive, now: now)
        tracker.watch(issue, threshold: "warning", now: now)
        let one = tracker.arrivals(in: [issue], from: .relay, enabled: enabled, pushActive: pushActive, now: now)
        #expect(one == [Arrival(id: issue.id, watched: true)])
        #expect(tracker.isWatchedAlert(issue.id))
        let duplicate = tracker.claimWarning(issue)
        #expect(!duplicate)
        let two = tracker.arrivals(in: [another], from: .relay, enabled: enabled, pushActive: pushActive, now: now)
        #expect(two == (enabled && !pushActive ? [Arrival(id: another.id, watched: false)] : []))
    }
}

@Test func notificationPayloadContainsRoutingOnlyAndValidatesSource() throws {
    let uuid = UUID()
    let target = AlertTarget(messageID: "capture_id", installationID: uuid, source: .listener)
    #expect(Set(target.userInfo.keys) == ["messageId", "installationId", "localListener"])
    #expect(AlertTarget(userInfo: target.userInfo, isPush: false) == target)
    #expect(AlertTarget(userInfo: target.userInfo, isPush: true)?.source == .relay)
    let payload = ["messageId": "opaque_id", "installationId": uuid.uuidString.lowercased()]
    #expect(AlertTarget(userInfo: payload, isPush: true)?.installationID == uuid)
    #expect(AlertTarget(userInfo: ["messageId": "missing-installation"], isPush: true) == nil)
    #expect(AlertTarget(userInfo: ["messageId": "../status", "installationId": uuid.uuidString], isPush: true) == nil)
}

@Test func tapsResolveDirectlyAndRejectExpiredDisconnectedOrRepairedConnections() async throws {
    let installation = UUID()
    let id = "outside-500"
    let relay = try Client(server: "https://relay.example.test")
    let listener = try Client(server: "http://127.0.0.1:1080")
    let target = AlertTarget(messageID: id, installationID: installation, source: .relay)
    let (mail, client) = try await target.resolve(installation: installation, listener: listener, relay: relay) { service, requested in
        #expect(service == relay)
        #expect(requested == id)
        return try sample(requested, [])
    }
    #expect(mail.id == id && client == relay)
    await #expect(throws: ClientError.self) {
        try await target.resolve(installation: UUID(), listener: listener, relay: relay) { _, id in try sample(id, []) }
    }
    await #expect(throws: ClientError.self) {
        try await target.resolve(installation: installation, listener: listener, relay: nil) { _, id in try sample(id, []) }
    }
    await #expect(throws: ClientError.self) {
        try await target.resolve(installation: installation, listener: listener, relay: relay) { _, _ in throw ClientError("Expired") }
    }
    await #expect(throws: ClientError.self) {
        try await target.resolve(installation: installation, listener: listener, relay: relay) { _, _ in try sample("wrong", []) }
    }
}

@Test func apnsRegistrationUsesHexAndOnlySpecifiesSandboxForDevelopment() throws {
    let token = Data([0, 10, 16, 254, 255])
    for development in [false, true] {
        let registration = Client.PushRegistration(token: token, sandbox: development)
        let data = try JSONEncoder().encode(registration)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["platform"] as? String == "apns")
        #expect(body["token"] as? String == "000a10feff")
        #expect(body["sandbox"] as? Bool == (development ? true : nil))
    }
}

@Test @MainActor func coldTapSurvivesUntilConsumedAndAnOlderTapCannotClearANewerOne() throws {
    let suite = "alerts.\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let alerts = MailAlerts(preferences: preferences)
    let target = AlertTarget(messageID: "exact", installationID: alerts.installationID, source: .relay)
    #expect(!alerts.enabled)
    #expect(alerts.tap == nil)
    #expect(alerts.shouldPresent(target, isPush: false))
    #expect(alerts.tap == nil)
    #expect(!alerts.shouldPresent(target, isPush: false))
    let relaunched = MailAlerts(preferences: preferences)
    #expect(relaunched.installationID == target.installationID)
    relaunched.open(target)
    let first = try #require(relaunched.tap)
    #expect(first.target.messageID == "exact")
    let second = AlertTarget(messageID: "new", installationID: target.installationID, source: .relay)
    relaunched.open(second)
    let mostRecent = try #require(relaunched.tap)
    relaunched.consumed(first)
    #expect(relaunched.tap?.target == second)
    relaunched.consumed(mostRecent)
    #expect(relaunched.tap == nil)
}

@Test func foregroundPushAndPollingShareTheSameWatchedWarning() throws {
    let issue = try sample("warning", [], finding: "link.localhost", severity: "warning")
    let now = issue.capturedAt
    var tracker = ArrivalTracker(now: now)
    _ = tracker.arrivals(in: [], from: .relay, enabled: true, pushActive: true, now: now)
    tracker.watch(issue, threshold: "warning", now: now)
    let claimed = tracker.claimWarning(issue)
    #expect(claimed)
    #expect(tracker.isWatchedAlert(issue.id))
    let followup = tracker.arrivals(in: [issue], from: .relay, enabled: true, pushActive: true, now: now)
    #expect(followup.isEmpty)
}

@Test func shortRetentionNeverGetsExtendedForNotificationTaps() throws {
    let item = try sample("near-expiry", [])
    let service = try Client.decoder().decode(ServiceStatus.self, from: Data(
        #"{"name":"Fleet","mode":"relay","retentionHours":0,"retentionSeconds":30}"#.utf8))
    let expiry = try service.expiration(for: item, now: item.capturedAt.addingTimeInterval(29.9))
    #expect(expiry == item.capturedAt.addingTimeInterval(30))
    #expect(throws: ClientError.self) { try service.expiration(for: item, now: expiry) }
    let legacy = try Client.decoder().decode(ServiceStatus.self, from: Data(
        #"{"name":"Fleet","mode":"relay","retentionHours":1}"#.utf8))
    #expect(try legacy.expiration(for: item, now: item.capturedAt) == item.capturedAt.addingTimeInterval(3600))
}

#if os(macOS)
@Test func liveRequestUsesPairedRelayAndOpaqueCursor() throws {
    let client = try Client(server: "https://relay.example.test", token: "reader")
    let id = UUID()
    let initial = try client.liveRequest(id: id, after: nil)
    #expect(initial.url?.path == "/v1/push/\(id.uuidString.lowercased())/events")
    #expect(initial.url?.query == nil)
    #expect(initial.value(forHTTPHeaderField: "Authorization") == "Bearer reader")
    #expect(initial.timeoutInterval > 20)
    let cursor = "next+batch &=keep%20"
    let next = try client.liveRequest(id: id, after: cursor)
    let components = try #require(next.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
    #expect(components.queryItems == [URLQueryItem(name: "after", value: cursor)])
    #expect(components.percentEncodedQuery?.contains("%2B") == true)
}

@Test func liveWakeAndPeriodicReadsAlertOnceForMirroredCapture() throws {
    let item = try sample("new-capture", [])
    let now = item.capturedAt
    var alerts = ArrivalTracker(now: now)
    _ = alerts.arrivals(in: [], from: .listener, enabled: true, pushActive: false, now: now)
    _ = alerts.arrivals(in: [], from: .relay, enabled: true, pushActive: false, now: now)
    let page = try Client.decoder().decode(LiveEvents.self, from: Data(
        #"{"cursor":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","messageIds":["new-capture"]}"#.utf8))
    var poll = LivePollState()
    let first = poll.receive(page, elapsed: .milliseconds(15))
    #expect(first.refresh && first.live && first.delay > .zero)
    #expect(poll.cursor == page.cursor)
    let new = alerts.arrivals(in: [item], from: .relay, enabled: true, pushActive: false, now: now)
    #expect(new == [Arrival(id: item.id, watched: false)])
    let duplicate = poll.receive(page, elapsed: .milliseconds(15))
    #expect(!duplicate.refresh && duplicate.delay > .seconds(1))
    #expect(alerts.arrivals(in: [item], from: .listener, enabled: true, pushActive: false, now: now).isEmpty)
    _ = poll.retry(after: LivePollError.invalidCursor)
    #expect(poll.cursor == nil)
    let replay = poll.receive(page, elapsed: .seconds(3))
    #expect(replay.refresh)
    #expect(alerts.arrivals(in: [item], from: .relay, enabled: true, pushActive: false, now: now).isEmpty)
}

@Test func longPollBacksOffAndResumesFromCursor() {
    let page = LiveEvents(cursor: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", messageIds: [])
    var state = LivePollState()
    let empty = state.receive(page, elapsed: .milliseconds(100))
    let repeated = state.receive(page, elapsed: .milliseconds(10))
    #expect(!empty.refresh && !empty.live && empty.delay >= .seconds(2))
    #expect(repeated.delay > empty.delay)
    let timeout = state.receive(page, elapsed: .seconds(15))
    #expect(timeout.live && !timeout.refresh && timeout.delay == .zero)
    let simultaneous = state.retry(after: LivePollError.alreadyPolling)
    #expect(simultaneous >= .seconds(1) && simultaneous <= .seconds(10))
    #expect(state.cursor == page.cursor)
    let disabled = state.retry(after: PushUnavailable.disabled)
    let unsupported = state.retry(after: PushUnavailable.unsupported)
    #expect(disabled >= .seconds(60))
    #expect(unsupported >= .seconds(60))
}
#endif

#if os(macOS)
private actor TestLiveRelay: LiveRelay {
    let slowRegistration: Bool
    var registrations = [UUID]()
    var polls = [UUID]()
    var removals = [UUID]()
    var cursor: String?
    var registrationFinished = false
    var interrupted = false

    init(slowRegistration: Bool) { self.slowRegistration = slowRegistration }

    func registerLive(id: UUID) async throws {
        registrations.append(id)
        if slowRegistration { try await Task.sleep(for: .milliseconds(150)) }
        registrationFinished = true
    }

    func events(id: UUID, after: String?) async throws -> LiveEvents {
        polls.append(id)
        cursor = after
        if after == nil { return LiveEvents(cursor: String(repeating: "a", count: 32), messageIds: ["first"]) }
        do { try await Task.sleep(for: .seconds(8)) }
        catch { interrupted = true; throw error }
        return LiveEvents(cursor: after ?? "", messageIds: [])
    }

    func removePush(id: UUID) async throws {
        #expect(registrationFinished)
        removals.append(id)
    }
}

@Test @MainActor func disablingLiveWaitsForRegistrationToFinishBeforeDeleting() async throws {
    let relay = TestLiveRelay(slowRegistration: true)
    let id = UUID()
    let subscription = LiveSubscription(id: id, relay: relay, status: { _ in }, wake: {})
    for _ in 0..<100 {
        if await !relay.registrations.isEmpty { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    try await subscription.remove()
    #expect(await relay.registrations == [id])
    #expect(await relay.polls.isEmpty)
    #expect(await relay.removals == [id])
}

@Test @MainActor func liveWakeAdvancesCursorAndDisconnectCancelsTheNextWait() async throws {
    let relay = TestLiveRelay(slowRegistration: false)
    let id = UUID()
    var wakes = 0
    var active = false
    let subscription = LiveSubscription(id: id, relay: relay) { active = $0 } wake: { wakes += 1 }
    for _ in 0..<150 {
        if await relay.polls.count >= 2 { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    try await subscription.remove()
    #expect(await relay.registrations == [id])
    #expect(await relay.polls == [id, id])
    #expect(await relay.cursor == String(repeating: "a", count: 32))
    #expect(await relay.interrupted)
    #expect(await relay.removals == [id])
    #expect(active && wakes == 1)
}
#endif
