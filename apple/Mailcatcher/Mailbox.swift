import Foundation
import Observation

struct Feed: Equatable, Sendable {
    var status: ServiceStatus?
    var messages: [Message] = []
    var error: String?
    var lastRefresh: Date?
    var accessDenied = false

    static func updated(_ client: Client?, previous: Feed) async -> Feed {
        guard let client else { return Feed() }
        do {
            async let status = client.status()
            async let messages = client.inbox()
            return try await Feed(status: status, messages: messages, lastRefresh: .now)
        } catch {
            var cached = previous
            cached.error = error.localizedDescription
            // Keep an in-memory snapshot through a temporary outage, bounded by
            // the service retention window. Never write message bodies to disk.
            let cutoff = Date.now.addingTimeInterval(-(previous.status?.retention ?? 0))
            cached.messages.removeAll { $0.capturedAt <= cutoff }
            if error is AccessDenied {
                cached.accessDenied = true
                cached.messages.removeAll()
            }
            return cached
        }
    }
}

@MainActor @Observable
final class Mailbox {
    #if os(macOS)
    private let listener = Listener()
    @ObservationIgnored private var pendingWake: UUID?
    private(set) var usesSystemListener = false
    #endif
    private(set) var local: Client?
    private(set) var relay: Client?
    private(set) var nearby = Feed()
    private(set) var fleet = Feed()
    private(set) var messages: [Message] = []
    private(set) var pending: [PairRequest] = []
    private(set) var starting = false
    private(set) var refreshing = false
    private(set) var started = false
    private(set) var credentialError: String?
    private(set) var approvalError: String?
    @ObservationIgnored private var details: [Message] = []
    @ObservationIgnored private var generation = 0
    let alerts = MailAlerts()
    var watched: [String: String] { alerts.watches }
    @ObservationIgnored private var opened: (message: Message, client: Client, expires: Date)?
    @ObservationIgnored private var releaseOpened: Task<Void, Never>?
    private(set) var canOpenAlerts = false

    var projects: [String] { Set(messages.map(\.project)).sorted() }
    var stations: [String] {
        let remote = fleet.status?.workstations?.map(\.name) ?? []
        let workstation = nearby.status.map { [$0.name] } ?? []
        return Set(messages.map(\.workstation) + remote + workstation).sorted()
    }

    var hasExpiredUploads: Bool {
        (nearby.status?.expiredUploads ?? 0) > 0 || (fleet.status?.expiredUploads ?? 0) > 0 ||
        (fleet.status?.workstations ?? []).contains { ($0.expiredUploads ?? 0) > 0 }
    }
    var partial: Bool {
        hasExpiredUploads || nearby.error != nil || fleet.error != nil || (nearby.status?.pending ?? 0) > 0 ||
        (fleet.status?.workstations ?? []).contains { ($0.pending ?? 0) > 0 || !$0.recent }
    }

    var connectionIssue: String? { credentialError ?? nearby.error ?? fleet.error }
    var listening: Bool { nearby.status?.smtp?.isEmpty == false && nearby.error == nil }
    func online(deviceID: String) -> Bool {
        fleet.error == nil && fleet.status?.workstations?.contains { $0.id == deviceID && $0.recent } == true
    }

    // Inbox filters group captures by the workstation name carried in each message.
    func online(_ station: String) -> Bool {
        if nearby.status?.name == station && listening { return true }
        return fleet.error == nil && fleet.status?.workstations?.contains { $0.name == station && $0.recent } == true
    }

    func begin() async {
        if !started {
            started = true
            do { relay = try ReaderKeychain.relay.load() }
            catch { credentialError = error.localizedDescription }
            #if os(macOS)
            alerts.onLiveMail = { [weak self] id in
                guard let self, alerts.installationID == id, alerts.enabled else { return }
                // A page can arrive just after a periodic inbox request starts.
                // Coalesce those wakes into one follow-up instead of losing them.
                if refreshing { pendingWake = id }
                else { await refresh() }
            }
            do {
                if let reader = try ReaderKeychain.local.load(), reader.base.absoluteString == Listener.address {
                    local = reader
                    usesSystemListener = true
                }
            } catch { nearby.error = error.localizedDescription }
            #endif
            alerts.start(relay: relay)
        }
        #if os(macOS)
        if local == nil && !starting { await startListener() }
        #endif
        canOpenAlerts = true
        await refresh()
    }

    #if os(macOS)
    func connectSystemListener(_ token: String) async throws {
        let reader = try Client(server: Listener.address, token: token)
        guard try await reader.status().mode == "listener" else {
            throw ClientError("The local service is not a workstation listener.")
        }
        try Task.checkCancellation()
        try ReaderKeychain.local.save(reader)
        generation += 1
        usesSystemListener = true
        local = reader
        opened = nil
        await alerts.changePairing(to: relay)
        nearby = Feed()
        merge()
        await refresh()
    }

    func forgetSystemListener() async throws {
        try ReaderKeychain.local.remove()
        generation += 1
        usesSystemListener = false
        local = nil
        opened = nil
        await alerts.changePairing(to: relay)
        nearby = Feed(error: "Reconnect to your system listener or retry the built-in listener.")
        merge()
    }

    func startListener() async {
        guard !starting else { return }
        if usesSystemListener { await refresh(); return }
        starting = true
        defer { starting = false }
        do {
            local = try await listener.start()
            canOpenAlerts = true
            await refresh()
        } catch is CancellationError {
            return
        } catch {
            nearby.error = error.localizedDescription
        }
    }
    func stopListener() { listener.stop() }
    #endif

    func connect(_ client: Client) async throws {
        guard !client.token.isEmpty else { throw ClientError("Enter your relay’s owner token.") }
        let status = try await client.status()
        guard status.mode == "relay" else { throw ClientError("Use the address of the relay, not a workstation.") }
        try Task.checkCancellation()
        try ReaderKeychain.relay.save(client)
        resetRelay(to: client)
        await alerts.changePairing(to: client)
        await refresh()
    }

    func disconnect() async throws {
        try ReaderKeychain.relay.remove()
        resetRelay(to: nil)
        await alerts.changePairing(to: nil)
    }

    private func resetRelay(to client: Client?) {
        generation += 1
        relay = client
        credentialError = nil
        approvalError = nil
        pending = []
        fleet = Feed()
        details.removeAll()
        opened = nil
        merge()
    }

    func refresh(scheduled: Bool = false) async {
        guard !refreshing, local != nil || relay != nil else { return }
        refreshing = true
        defer { refreshing = false }
        #if os(macOS)
        // Live events replace frequent relay inbox reads. Keep polling the
        // listener, approval requests and watched runs at their usual cadence.
        let age = fleet.lastRefresh.map { Date.now.timeIntervalSince($0) } ?? .infinity
        let skipRelay = scheduled && alerts.liveActive && watched.isEmpty && fleet.error == nil && age < 30
        await update(skipRelay: skipRelay)
        while let id = pendingWake {
            pendingWake = nil
            if !Task.isCancelled && alerts.enabled && alerts.installationID == id {
                await update(skipRelay: false)
            }
        }
        #else
        await update(skipRelay: false)
        #endif
    }

    private func update(skipRelay: Bool) async {
        let revision = generation
        let previous = fleet
        async let remote = skipRelay ? previous : Feed.updated(relay, previous: previous)
        async let here = Feed.updated(local, previous: nearby)
        let newNearby = await here
        guard !Task.isCancelled, revision == generation else { return }
        if local != nil {
            nearby = newNearby
            if newNearby.accessDenied && opened?.client == local { opened = nil }
            // Keep local SMTP responsive even if the remote connection times out.
            if relay != nil { merge() }
            await alerts.observe(nearby, source: .listener)
        }
        let newFleet = await remote
        guard !Task.isCancelled, revision == generation else { return }
        fleet = newFleet
        if newFleet.accessDenied && opened?.client == relay { opened = nil }
        merge()
        if !skipRelay { await alerts.observe(fleet, source: .relay) }
        guard !Task.isCancelled, revision == generation else { return }
        if let relay, fleet.error == nil {
            do {
                let approvals = try await relay.pendingRequests()
                guard revision == generation else { return }
                pending = approvals
                approvalError = nil
            } catch {
                guard revision == generation else { return }
                approvalError = error.localizedDescription
            }
        }
    }

    private func merge() {
        var byID = [String: Message]()
        let combined = fleet.error == nil ? nearby.messages + fleet.messages : fleet.messages + nearby.messages
        for message in combined { byID[message.id] = message }
        if let pinned = opened {
            if pinned.expires <= Date.now || byID[pinned.message.id] != nil ||
                (pinned.client != local && pinned.client != relay) {
                opened = nil
            } else {
                byID[pinned.message.id] = pinned.message
            }
        }
        let merged = byID.values.sorted {
            $0.capturedAt == $1.capturedAt ? $0.id > $1.id : $0.capturedAt > $1.capturedAt
        }
        if messages != merged { messages = merged }
        details.removeAll { byID[$0.id]?.labels != $0.labels || byID[$0.id]?.workstation != $0.workstation }
    }

    private func service(_ id: String) throws -> Client {
        if let opened, opened.message.id == id && opened.expires > .now { return opened.client }
        if let relay, fleet.error == nil, fleet.messages.contains(where: { $0.id == id }) { return relay }
        if let local, nearby.messages.contains(where: { $0.id == id }) { return local }
        if let relay, fleet.messages.contains(where: { $0.id == id }) { return relay }
        throw ClientError("This message is no longer in the inbox.")
    }

    func message(_ id: String) async throws -> Message {
        if let loaded = details.first(where: { $0.id == id }) { return loaded }
        let revision = generation
        let full = try await service(id).message(id)
        guard revision == generation, messages.contains(where: { $0.id == id }) else { throw CancellationError() }
        remember(full)
        return full
    }

    // Notification taps resolve by ID even if the capture has moved beyond
    // the recent inbox. Authorize against the same pairing that issued it.
    func openAlert(_ request: MailTap) async throws -> Message {
        let target = request.target
        let (full, client) = try await target.resolve(installation: alerts.installationID, listener: local, relay: relay)
        let feed = target.source == .listener ? nearby : fleet
        let status: ServiceStatus
        if let known = feed.status { status = known }
        else { status = try await client.status() }
        try Task.checkCancellation()
        guard alerts.tap == request, target.installationID == alerts.installationID,
              client == (target.source == .listener ? local : relay) else { throw CancellationError() }
        let expiry = try status.expiration(for: full)
        releaseOpened?.cancel()
        opened = (full, client, expiry)
        merge()
        if opened != nil {
            let pinnedID = full.id
            releaseOpened = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow))) }
                catch { return }
                guard let self, opened?.message.id == pinnedID else { return }
                opened = nil
                merge()
            }
        }
        remember(full)
        return full
    }

    private func remember(_ full: Message) {
        details.removeAll { $0.id == full.id }
        details.insert(full, at: 0)
        while details.count > 1 && (details.count > 12 || details.reduce(0, { $0 + $1.size }) > 12_000_000) {
            details.removeLast()
        }
    }

    func comparison(for selected: Message) async throws -> Comparison {
        let client = try service(selected.id)
        let result = try await client.comparison(for: selected)
        guard try service(selected.id) == client else { throw ClientError("The active connection changed. Try again.") }
        return result
    }

    func saveTags(_ tags: [String], for id: String) async throws {
        let client = try service(id)
        let updated = try await client.replaceTags(for: id, tags: tags)
        guard try service(id) == client else { throw ClientError("The active connection changed. Try again.") }
        generation += 1
        if opened?.message.id == id {
            opened?.message = updated
        } else if client == relay, let index = fleet.messages.firstIndex(where: { $0.id == id }) {
            fleet.messages[index] = updated
        } else if let index = nearby.messages.firstIndex(where: { $0.id == id }) {
            nearby.messages[index] = updated
        }
        merge()
        remember(updated)
    }

    func watch(_ message: Message, threshold: String?) async throws {
        try await alerts.watch(message, threshold: threshold)
    }
}

extension StationStatus {
    var recent: Bool {
        guard let lastSeen, let date = Client.date(lastSeen) else { return false }
        return Date.now.timeIntervalSince(date) < 120
    }
}
