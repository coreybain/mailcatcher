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
            async let status = client.status(includeProjects: true, previous: previous.status)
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
                cached.status?.projects = nil
                cached.status?.projectAssignments = nil
                cached.status?.projectSettings = nil
                cached.status?.savedIDs = nil
                cached.status?.trashedIDs = nil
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
    @ObservationIgnored private var nextListenerAttempt = Date.distantPast
    @ObservationIgnored private var listenerWanted = false
    @ObservationIgnored private var pendingWake: UUID?
    private(set) var usesSystemListener = false
    private(set) var changingUploads = false
    private(set) var uploadRequest: PairRequest?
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
    let alerts: MailAlerts
    var watched: [String: String] { alerts.watches }
    @ObservationIgnored private var opened: (message: Message, client: Client, expires: Date)?
    @ObservationIgnored private var releaseOpened: Task<Void, Never>?
    private(set) var canOpenAlerts = false

    let projectLibrary: ProjectLibrary

    init(local: Client? = nil, relay: Client? = nil, defaults: UserDefaults = .standard) {
        self.local = local
        self.relay = relay
        self.projectLibrary = ProjectLibrary(defaults: defaults)
        self.alerts = MailAlerts(preferences: defaults)
    }

    private var projectStatus: ServiceStatus? { relay == nil ? nearby.status : fleet.status }
    var projectAssignments: [String: String] { projectStatus?.projectAssignments ?? [:] }
    var projectRules: [String: [String]]? { projectStatus?.projects }
    var projectOptions: [String: ProjectOptions]? {
        guard var options = projectStatus?.projectSettings else { return nil }
        if relay != nil, let localOptions = nearby.status?.projectSettings {
            for (name, local) in localOptions where local.smtpPort != 0 {
                options[name, default: ProjectOptions()].smtpPort = local.smtpPort
            }
        }
        return options
    }
    var savedIDs: Set<String> { projectStatus?.savedIDs ?? [] }
    var trashedIDs: Set<String> { projectStatus?.trashedIDs ?? [] }
    var projects: [String] {
        Set(messages.map(\.project)).union((projectRules ?? [:]).keys).sorted()
    }
    var sidebarProjects: [String] {
        projects.filter { projectOptions?[$0]?.archived != true }.sorted { a, b in
            let left = preferences(for: a).pinned, right = preferences(for: b).pinned
            if left != right { return left }
            return projectTitle(a).localizedStandardCompare(projectTitle(b)) == .orderedAscending
        }
    }

    func projectTitle(_ name: String) -> String { projectOptions?[name]?.title(name) ?? name }

    func preferences(for name: String) -> ProjectPreferences { projectLibrary.preferences(for: name) }

    func previewProject(name: String, senders: [String], options: ProjectOptions) -> Int {
        var rules = projectRules ?? [:], details = projectOptions ?? [:]
        rules[name] = senders
        details[name] = options
        let matcher = ProjectMatcher(rules, details, assignments: projectAssignments)
        return messages.filter {
            let next = matcher.project(for: $0)
            return next != $0.project && (next == name || $0.project == name)
        }.count
    }

    func saveProject(name: String, senders: [String], previous: [String]?, remove: Bool) async throws {
        try await editProject(name: name, senders: senders, previous: previous, options: nil,
                              previousOptions: nil, remove: remove)
    }

    func saveProjectSettings(name: String, senders: [String], previous: [String]?, options: ProjectOptions,
                             previousOptions: ProjectOptions?, preferences: ProjectPreferences, remove: Bool) async throws {
        guard projectOptions != nil else { throw ClientError("Update the listener or relay to change project settings.") }
        let originalRelay = relay
        var shared = options, prior = previousOptions
        let desiredPort = remove ? 0 : options.smtpPort
        let changePort = relay != nil && desiredPort != (previousOptions?.smtpPort ?? 0)
        var rollback: (() async throws -> Void)?
        if relay != nil {
            shared.smtpPort = 0
            prior?.smtpPort = 0
            if changePort {
                guard let local, let status = nearby.status, status.projectSettings != nil, listening else {
                    throw ClientError("Connect to an updated listener on this Mac to change its SMTP port.")
                }
                let current = status.projectSettings?[name]
                guard (current?.smtpPort ?? 0) == (previousOptions?.smtpPort ?? 0) else {
                    throw ClientError("The SMTP port changed. Reopen the project and try again.")
                }
                let old = status.projects?[name]
                var next = current ?? ProjectOptions()
                next.smtpPort = desiredPort
                let applied = try await local.editProjectSettings(name: name, senders: old ?? [], previous: old,
                    remove: false, settings: next, previousSettings: current)
                rollback = {
                    _ = try await local.editProjectSettings(name: name, senders: old ?? [], previous: applied.projects[name],
                        remove: old == nil, settings: current ?? ProjectOptions(), previousSettings: applied.projectSettings?[name])
                }
            }
        }
        do {
            guard originalRelay == relay else { throw CancellationError() }
            try await editProject(name: name, senders: senders, previous: previous, options: shared,
                                  previousOptions: prior, remove: remove)
        } catch {
            if let rollback {
                do { try await rollback() }
                catch { throw ClientError("Couldn’t restore the previous local port. Check the listener and project settings.") }
            }
            throw error
        }
        projectLibrary.set(remove ? nil : preferences, for: name)
    }

    private func editProject(name: String, senders: [String], previous: [String]?, options: ProjectOptions?,
                             previousOptions: ProjectOptions?, remove: Bool) async throws {
        guard let client = relay ?? local else { throw ClientError("Connect to an inbox first.") }
        let catalog = try await client.editProjectSettings(name: name, senders: senders, previous: previous,
            remove: remove, settings: options, previousSettings: previousOptions)
        guard client == (relay ?? local) else { throw CancellationError() }
        generation += 1
        if relay != nil {
            fleet.status?.projectRevision = nil
            fleet.status?.projects = catalog.projects
            fleet.status?.projectSettings = catalog.projectSettings
        } else {
            nearby.status?.projectRevision = nil
            nearby.status?.projects = catalog.projects
            nearby.status?.projectSettings = catalog.projectSettings
        }
        if remove { projectLibrary.set(nil, for: name) }
        merge()
        if catalog.projectSettings != nil { await refreshAfterEdit() }
        guard client == (relay ?? local) else { throw CancellationError() }
    }

    #if os(macOS)
    func previewAssignment(name: String, ids: [String], selectedOnly: Bool = false) async throws -> AssignmentDraft {
        guard let client = relay ?? local, projectStatus?.projectAssignments != nil else {
            throw ClientError("Connect to a listener or relay that supports assigning emails. Update the service if needed.")
        }
        guard projectRules?[name] != nil, projectOptions?[name]?.archived != true else {
            throw ClientError("Save this project in Project Settings before assigning emails to it.")
        }
        let requested = Set(ids)
        let selected = messages.filter { requested.contains($0.id) }
        guard let first = selected.first, selected.count == requested.count else {
            throw ClientError("The selection changed. Select the emails again.")
        }
        if relay != nil {
            let uploaded = Set(fleet.messages.map(\.id))
            let localOnly = Set(nearby.messages.map(\.id)).subtracting(uploaded)
            if !requested.isDisjoint(with: localOnly), (nearby.status?.pending ?? 0) > 0 {
                throw ClientError("Some selected mail is waiting to upload. Try again after it syncs.")
            }
        }
        let request = AssignmentRequest(name: name, ids: requested.sorted(), selectedOnly: selectedOnly)
        let preview = try await client.assignment(request)
        guard client == (relay ?? local) else { throw CancellationError() }
        guard let choices = preview.choices, choices.first?.scope == .selected else {
            throw ClientError("The service couldn’t preview this assignment.")
        }
        return AssignmentDraft(request: request, client: client, preview: preview, subject: first.title,
            sender: first.projectSender ?? first.from)
    }

    @discardableResult
    func applyAssignment(_ request: AssignmentRequest, client: Client) async throws -> String? {
        guard client == (relay ?? local) else { throw CancellationError() }
        let response = try await client.assignment(request)
        guard client == (relay ?? local) else { throw CancellationError() }
        generation += 1
        await refreshAfterEdit()
        guard client == (relay ?? local) else { throw CancellationError() }
        return response.undo
    }
    #endif

    // A paired reader can already see a local capture while the relay is
    // waiting for its upload. Shared actions can only affect the relay copy.
    func localOnlyCount(in name: String, excluding ids: [String], clearing: Bool) -> Int {
        guard relay != nil else { return 0 }
        let included = Set(ids)
        let local = Set(nearby.messages.map(\.id))
        let saved = savedIDs
        return messages.filter {
            $0.project == name && local.contains($0.id) && !included.contains($0.id) && !(clearing && saved.contains($0.id))
        }.count
    }

    @discardableResult
    func projectAction(_ action: ProjectAction, name: String, ids: [String] = []) async throws -> [String] {
        guard let client = relay ?? local, projectOptions != nil else {
            throw ClientError("Connect to an updated listener or relay to use project actions.")
        }
        let affected = try await client.projectAction(action, name: name, ids: ids)
        guard client == (relay ?? local) else { throw CancellationError() }
        if action == .list || action == .preview || action == .hidden { return affected }
        if (action == .save || action == .unsave) && affected.isEmpty {
            if relay != nil, nearby.messages.contains(where: { ids.contains($0.id) }) {
                throw ClientError("This message is only on this Mac. Upload it to the relay before changing saved examples.")
            }
            throw ClientError("This message has expired or is no longer available.")
        }
        generation += 1
        var saved = savedIDs, trash = trashedIDs
        switch action {
        case .save: saved.formUnion(affected)
        case .unsave: saved.subtract(affected)
        case .trash: trash.formUnion(affected)
        case .restore: trash.subtract(affected)
        default: break
        }
        if relay != nil {
            fleet.status?.savedIDs = saved
            fleet.status?.trashedIDs = trash
        } else {
            nearby.status?.savedIDs = saved
            nearby.status?.trashedIDs = trash
        }
        merge()
        await refreshAfterEdit()
        guard client == (relay ?? local) else { throw CancellationError() }
        return affected
    }

    var localUploader: StationStatus? {
        guard let relay, let localStatus = nearby.status, !nearby.accessDenied else { return nil }
        return fleet.status?.localUploader(for: localStatus, relay: relay.base)
    }

    var stationAlias: (local: String, fleet: String)? {
        guard let localName = nearby.status?.name, let upload = localUploader, localName != upload.name,
              fleet.status?.workstations?.contains(where: { $0.name == localName }) != true else { return nil }
        return (localName, upload.name)
    }

    func stationTitle(_ name: String) -> String {
        guard let alias = stationAlias, name == alias.local else { return name }
        return alias.fleet
    }

    var stations: [String] {
        let remote = fleet.status?.workstations?.map(\.name) ?? []
        let workstation = nearby.status.map { [$0.name] } ?? []
        var names = Set(messages.map(\.workstation) + remote + workstation)
        if let alias = stationAlias { names.remove(alias.local) }
        return names.sorted()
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
        if listening && (nearby.status?.name == station || localUploader?.name == station) { return true }
        return fleet.error == nil && fleet.status?.workstations?.contains { $0.name == station && $0.recent } == true
    }

    func begin() async {
        if !started {
            started = true
            #if DEBUG && os(macOS)
            if let clients = MacScenes.clients { local = clients.local; relay = clients.relay; usesSystemListener = true; await refresh(); return }
            #endif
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
        listenerWanted = false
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
        listenerWanted = false
        local = nil
        opened = nil
        await alerts.changePairing(to: relay)
        nearby = Feed(error: "Reconnect to your system listener or retry the built-in listener.")
        merge()
    }

    func startListener() async {
        guard !starting else { return }
        if usesSystemListener { await refresh(); return }
        listenerWanted = true
        nextListenerAttempt = .now.addingTimeInterval(20)
        starting = true
        defer { starting = false }
        do {
            let client = try await listener.start()
            guard listenerWanted, !usesSystemListener else { return }
            local = client
            canOpenAlerts = true
            await refresh()
        } catch is CancellationError {
            return
        } catch {
            nearby.error = error.localizedDescription
        }
    }
    func changeUploads(_ enabled: Bool, unpair: Bool = false) async throws {
        guard !changingUploads, let local, !usesSystemListener, listening else { return }
        changingUploads = true
        defer { changingUploads = false }
        let state = nearby.status?.relayState ?? "off"
        if unpair || (!enabled && state == "pending") {
            try await local.stopUploads()
            uploadRequest = nil
        } else if enabled && ["off", "expired", "revoked"].contains(state) {
            guard let relay else { throw ClientError("Connect a fleet first.") }
            let reader = fleet.status?.readers?.first { $0.id == fleet.status?.deviceID }
            uploadRequest = try await local.requestUpload(to: relay.base, name: reader?.name ?? Listener.computerName)
        } else {
            try await local.setUploads(enabled: enabled)
        }
        // Discard polls that started before the change, even with live events enabled.
        let updated = try await local.status(includeProjects: true)
        guard self.local == local else { return }
        generation += 1
        nearby.status = updated
        await refresh()
    }

    func stopListener() {
        listenerWanted = false
        listener.stop()
    }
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

    // Edits invalidate any in-flight poll. Replace it even when refresh() would
    // skip a second request, so restored messages and new labels appear now.
    private func refreshAfterEdit() async {
        if refreshing { await update(skipRelay: false) }
        else { await refresh() }
    }

    func refresh(scheduled: Bool = false) async {
        #if os(macOS)
        if scheduled, listenerWanted, !usesSystemListener, !starting, !refreshing,
           listener.exited || local == nil || nearby.error != nil, Date.now >= nextListenerAttempt {
            await startListener()
            if listening { return }
        }
        #endif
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
            #if os(macOS)
            if newNearby.status?.relayState != "pending" && !changingUploads { uploadRequest = nil }
            #endif
            if newNearby.accessDenied && opened?.client == local { opened = nil }
            // Keep local SMTP responsive even if the remote connection times out.
            merge()
            await observeMail(nearby, source: .listener)
        }
        let newFleet = await remote
        guard !Task.isCancelled, revision == generation else { return }
        fleet = newFleet
        if newFleet.accessDenied && opened?.client == relay { opened = nil }
        merge()
        if !skipRelay { await observeMail(fleet, source: .relay) }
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

    private func observeMail(_ feed: Feed, source: MailSource) async {
        let ids = Set(feed.messages.map(\.id))
        var resolved = feed
        resolved.messages = messages.filter { ids.contains($0.id) }
        await alerts.observe(resolved, source: source, library: projectLibrary)
    }

    private func merge() {
        let source = relay?.base.absoluteString ?? ProcessInfo.processInfo.environment["MAILCATCHER_DATA_DIR"] ?? "local"
        projectLibrary.select(source)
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
        for id in trashedIDs {
            byID[id] = nil
            if opened?.message.id == id { opened = nil }
        }
        let options = projectOptions ?? [:]
        let matcher = projectRules.map { ProjectMatcher($0, options, assignments: projectAssignments) }
        for (id, var message) in byID {
            if let matcher { message.project = matcher.project(for: message) }
            byID[id] = message.checked(for: options[message.project])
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
        guard !trashedIDs.contains(id) else { throw ClientError("This message is in Trash.") }
        if var loaded = details.first(where: { $0.id == id }) {
            if let summary = messages.first(where: { $0.id == id }) { loaded.project = summary.project }
            return loaded.checked(for: projectOptions?[loaded.project])
        }
        let revision = generation
        var full = try await service(id).message(id)
        guard revision == generation, let summary = messages.first(where: { $0.id == id }) else { throw CancellationError() }
        full.project = summary.project
        remember(full)
        return full.checked(for: projectOptions?[full.project])
    }

    // Notification taps resolve by ID even if the capture has moved beyond
    // the recent inbox. Authorize against the same pairing that issued it.
    func openAlert(_ request: MailTap) async throws -> Message {
        let target = request.target
        guard !trashedIDs.contains(target.messageID) else { throw ClientError("This message is in Trash.") }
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
        guard messages.contains(where: { $0.id == full.id }) else { throw ClientError("This message is no longer available.") }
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
        return full.checked(for: projectOptions?[full.project])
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

    func previewImages(_ message: Message, using anchor: String, hosts: [String]) async throws -> ImagePreview {
        let client = try service(anchor)
        let preview = try await client.previewImages(message.id, hosts: hosts)
        guard try service(anchor) == client else { throw CancellationError() }
        return preview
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
