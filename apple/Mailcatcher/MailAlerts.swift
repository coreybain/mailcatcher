import Foundation
import Observation
import UserNotifications
#if os(iOS)
import UIKit
#endif

@MainActor @Observable
final class MailAlerts {
    private let preferences: UserDefaults
    private let key: String
    private(set) var installationID: UUID
    private(set) var enabled: Bool
    private(set) var changing = false
    private(set) var pushActive = false
    private(set) var notice: String?
    private(set) var tap: MailTap?
    private(set) var eventID = UUID()
    private var tracker = ArrivalTracker()
    private var notifiedRuns = Set<String>()
    @ObservationIgnored private var presented = [String: Date]()
    @ObservationIgnored private var relay: Client?
    #if os(macOS)
    private(set) var liveActive = false
    @ObservationIgnored private var live: LiveSubscription?
    @ObservationIgnored var onLiveMail: ((UUID) async -> Void)?
    #else
    @ObservationIgnored private var remoteWork: Task<Void, Never>?
    @ObservationIgnored private var registrationPending = false
    @ObservationIgnored private var lastAttempt: Date?
    @ObservationIgnored private var registeredToken: Data?
    #endif

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        let suffix = ProcessInfo.processInfo.environment["MAILCATCHER_DATA_DIR"] ?? ""
        let key = "mailAlerts." + suffix
        self.key = key
        self.enabled = preferences.bool(forKey: key + ".enabled")
        let uuid = preferences.string(forKey: key + ".installation").flatMap(UUID.init(uuidString:)) ?? UUID()
        self.installationID = uuid
        preferences.set(uuid.uuidString, forKey: key + ".installation")
    }

    var watches: [String: String] { tracker.watches }

    func start(relay: Client?) {
        self.relay = relay
        if enabled { registerIfNeeded() }
    }

    func resume() {
        #if os(iOS)
        tracker.resume()
        if enabled { registerIfNeeded(returningToForeground: true) }
        #endif
    }

    func setEnabled(_ value: Bool) async {
        guard !changing, value != enabled else { return }
        changing = true
        defer { changing = false }
        notice = nil
        if value {
            let current = installationID
            do {
                try await authorize()
                guard current == installationID else { return }
                enabled = true
                preferences.set(true, forKey: key + ".enabled")
                tracker.resume()
                registerIfNeeded()
            } catch { notice = error.localizedDescription }
        } else {
            enabled = false
            preferences.set(false, forKey: key + ".enabled")
            await retireRegistration(for: relay)
        }
    }

    func changePairing(to client: Client?) async {
        let previous = relay
        relay = client
        tracker = ArrivalTracker()
        notifiedRuns.removeAll()
        notice = nil
        await retireRegistration(for: enabled ? previous : nil)
        if enabled, relay == client { registerIfNeeded() }
    }

    private func retireRegistration(for previousRelay: Client?) async {
        let previous = installationID
        installationID = UUID()
        preferences.set(installationID.uuidString, forKey: key + ".installation")
        presented.removeAll()
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
        #if os(macOS)
        let previousLive = live
        stopLive()
        do {
            if let previousLive { try await previousLive.remove() }
            else if let previousRelay { try await previousRelay.removePush(id: previous) }
        } catch {
            notice = "Couldn’t confirm removal with the relay. This Mac has stopped listening for those alerts."
        }
        #elseif !targetEnvironment(simulator)
        UIApplication.shared.unregisterForRemoteNotifications()
        registeredToken = nil
        registrationPending = false
        pushActive = false
        lastAttempt = nil
        // Serialize removal after an in-flight PUT so it cannot resurrect a
        // disabled registration. A late delivery still fails the UUID check.
        guard let previousRelay else { return }
        let previousWork = remoteWork
        let task = Task {
            await previousWork?.value
            do { try await previousRelay.removePush(id: previous) }
            catch {
                notice = "Couldn’t confirm removal with the relay. This device has stopped accepting alerts for that connection."
            }
        }
        remoteWork = task
        await task.value
        #endif
    }

    func watch(_ message: Message, threshold: String?) async throws {
        if threshold != nil { try await authorize() }
        tracker.watch(message, threshold: threshold)
    }

    private func authorize() async throws {
        let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        guard granted else { throw ClientError("Allow notifications for Mailcatcher in Settings.") }
    }

    func observe(_ feed: Feed, source: MailSource, library: ProjectLibrary? = nil) async {
        guard feed.error == nil, feed.lastRefresh != nil else { return }
        let current = installationID
        let arrivals = tracker.arrivals(in: feed.messages, from: source, enabled: enabled, pushActive: pushActive)
        for item in arrivals {
            guard current == installationID, !Task.isCancelled else { return }
            guard let message = feed.messages.first(where: { $0.id == item.id }) else { continue }
            let prefs = library?.preferences(for: message.project) ?? ProjectPreferences()
            // The user explicitly requested a one-shot warning for this run.
            // The tracker already claimed it, so generic filters must not drop it.
            guard item.watched || prefs.allows(message, hour: Calendar.current.component(.hour, from: .now)) else { continue }
            if prefs.groupByRun && message.hasRun && !item.watched {
                guard notifiedRuns.insert(message.watchKey).inserted else { continue }
            }
            let target = AlertTarget(messageID: item.id, installationID: current, source: source)
            await post(target, watched: item.watched, sound: prefs.sound)
        }
        #if os(iOS)
        if enabled { registerIfNeeded() }
        #endif
    }

    private func post(_ target: AlertTarget, watched: Bool, sound: String = "default") async {
        guard target.installationID == installationID else { return }
        let content = UNMutableNotificationContent()
        content.title = watched ? "A watched run needs attention" : "New test email"
        content.body = "Tap to open the message in Mailcatcher."
        switch sound {
        case "none": content.sound = nil
        case "default": content.sound = .default
        default: content.sound = UNNotificationSound(named: UNNotificationSoundName(rawValue: sound + ".aiff"))
        }
        content.userInfo = target.userInfo
        let id = "mail.\(target.installationID).\(target.messageID)"
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        do { try await UNUserNotificationCenter.current().add(request) }
        catch { notice = "Couldn’t show an alert. Check notification permissions in Settings." }
    }

    // A push contains no inspection data. If the foreground app is watching a
    // run, resolve its findings and replace the generic banner with the warning.
    func presentPush(_ target: AlertTarget, summary: Message?) async -> Bool {
        guard target.installationID == installationID, enabled, let relay else { return false }
        if !tracker.watches.isEmpty {
            if tracker.isWatchedAlert(target.messageID) { return false }
            let capture: Message?
            if let summary { capture = summary }
            else { capture = try? await relay.message(target.messageID) }
            guard target.installationID == installationID, enabled,
                  !tracker.isWatchedAlert(target.messageID) else { return false }
            if let capture, capture.id == target.messageID, tracker.claimWarning(capture) {
                Task { await post(target, watched: true) }
                return false
            }
        }
        return shouldPresent(target, isPush: true)
    }

    func shouldPresent(_ target: AlertTarget, isPush: Bool, now: Date = .now) -> Bool {
        guard target.installationID == installationID, !isPush || enabled else { return false }
        presented = presented.filter { now.timeIntervalSince($0.value) < 300 }
        guard presented[target.messageID] == nil else { return false }
        presented[target.messageID] = now
        return true
    }

    func open(_ target: AlertTarget) {
        let request = MailTap(target: target)
        tap = request
        eventID = request.id
    }

    func consumed(_ request: MailTap) {
        if tap == request { tap = nil }
    }

    #if os(macOS)
    func stopLive() {
        live?.cancel()
        live = nil
        liveActive = false
    }

    private func startLive() {
        guard let relay, enabled, live == nil else { return }
        let id = installationID
        live = LiveSubscription(id: id, relay: relay) { [weak self] active in
            guard self?.installationID == id else { return }
            self?.liveActive = active
        } wake: { [weak self] in
            guard self?.installationID == id else { return }
            await self?.onLiveMail?(id)
        }
    }
    #endif

    private func registerIfNeeded(returningToForeground: Bool = false) {
        #if os(macOS)
        startLive()
        #elseif !targetEnvironment(simulator)
        guard relay != nil, enabled else { return }
        if let lastAttempt {
            let elapsed = Date.now.timeIntervalSince(lastAttempt)
            if registrationPending && elapsed > 30 { registrationFailed() }
            // Revalidate unchanged tokens as well. The relay may have removed
            // its subscription after APNs reported a token as unregistered.
            let interval: TimeInterval = pushActive && !returningToForeground ? 900 : 60
            if elapsed < interval { return }
        }
        guard !registrationPending else { return }
        lastAttempt = .now
        registrationPending = true
        UIApplication.shared.registerForRemoteNotifications()
        #endif
    }

    #if os(iOS)
    func registered(_ token: Data) {
        guard enabled, let client = relay else { return }
        if registeredToken == token && pushActive && !registrationPending { return }
        let current = installationID
        let previousWork = remoteWork
        let task = Task {
            await previousWork?.value
            guard current == installationID, enabled else { return }
            #if APNS_SANDBOX
            let sandbox = true
            #else
            let sandbox = false
            #endif
            do {
                try await client.registerPush(id: current, token: token, sandbox: sandbox)
                guard current == installationID, enabled else { return }
                registeredToken = token
                registrationPending = false
                pushActive = true
                notice = nil
            } catch {
                if current == installationID { registrationFailed(error as? PushUnavailable) }
            }
        }
        remoteWork = task
    }

    func registrationFailed(_ failure: PushUnavailable? = nil) {
        registrationPending = false
        pushActive = false
        guard enabled, relay != nil else { return }
        let reason = failure?.errorDescription ?? "Background delivery isn’t available."
        notice = reason + " Mailcatcher will check for new mail while it’s open."
    }
    #endif
}
