import Foundation

struct ImagePreview: Decodable, Sendable {
    let html: String
    let failed: Int
}

struct StationStatus: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    let pending: Int?
    let expiredUploads: Int?
    let lastSeen: String?
    let lastSync: String?
    var version: String?
    var startedAt: String?
    var diskFree: Int64?
    var capturedToday: Int?
    var retentionSeconds: Int?
    var managed: Bool?
}

struct ServiceStatus: Codable, Sendable, Equatable {
    let name: String
    let mode: String
    let smtp: String?
    let pending: Int?
    let expiredUploads: Int?
    let retentionHours: Int?
    let retentionSeconds: Int?
    let relayState: String?
    let relayURL: String?
    let uploaderID: String?
    let canToggleUploads: Bool?
    let workstations: [StationStatus]?
    let readers: [StationStatus]?
    let deviceID: String?
    let webbuildr: Bool?
    var version: String?
    var activeRuns: Int?
    var features: [String]?
    var libraryRevision: String?
    var projects: [String: [String]]?
    var projectAssignments: [String: String]?
    var projectRevision: String?
    var projectSettings: [String: ProjectOptions]?
    var projectSMTP: [String: String]?
    var savedIDs: Set<String>?
    var trashedIDs: Set<String>?

    var retention: TimeInterval? {
        if let retentionSeconds { return max(0, Double(retentionSeconds)) }
        return retentionHours.map { max(0, Double($0)) * 3600 }
    }

    func expiration(for message: Message, now: Date = .now) throws -> Date {
        guard let retention else { throw ClientError("The service didn’t report a retention window.") }
        let expires = message.capturedAt.addingTimeInterval(retention)
        guard expires > now else { throw ClientError("This capture has expired.") }
        return expires
    }
}

struct PairRequest: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let code: String
    let name: String?
    let role: String?
    let secret: String?
    let signIn: String?

    func approvalURL() throws -> URL {
        guard id.range(of: #"^[A-Za-z0-9_-]{22}$"#, options: .regularExpression) != nil,
              code.utf8.count == 6, code.utf8.allSatisfy({ 48...57 ~= $0 }),
              let signIn, let url = LinkTarget.webURL(signIn), url.scheme == "https",
              url.path(percentEncoded: true) == "/signin/", url.query == "request=" + id, url.fragment == nil else {
            throw ClientError("Check the Webbuildr sign-in address on your relay.")
        }
        return url
    }
}

private struct NoRedirect: Sendable {
    final class Delegate: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
    static let session = makeSession(timeout: 12)
    static let longPoll = makeSession(timeout: 25)

    private static func makeSession(timeout: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config, delegate: Delegate(), delegateQueue: nil)
    }
}

struct Client: Sendable, Equatable {
    let base: URL
    let token: String

    init(server: String, token: String = "") throws {
        let address = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = LinkTarget.webURL(address), url.query == nil, url.fragment == nil, url.path.isEmpty || url.path == "/",
              url.scheme?.lowercased() == "https" || LinkTarget.isLoopback(url) else {
            throw ClientError("Enter the HTTPS origin of your relay, without a path, query or fragment.")
        }
        self.base = url
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func date(_ raw: String) -> Date? {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw)) ??
        (try? Date.ISO8601FormatStyle().parse(raw))
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom {
            let value = try $0.singleValueContainer().decode(String.self)
            guard let date = date(value) else { throw ClientError("The service returned an invalid capture time.") }
            return date
        }
        return decoder
    }

    private func buildRequest(_ route: [String], _ method: String = "GET", body: Data? = nil,
        query: [URLQueryItem] = [], bearer: String? = nil) throws -> URLRequest {
        var url = base.appending(path: "v1")
        for part in route {
            guard !part.isEmpty, part != ".", part != ".." else { throw ClientError("Invalid service path.") }
            url.append(component: part)
        }
        if !query.isEmpty {
            var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
            parts?.queryItems = query
            if let escaped = parts?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B") {
                parts?.percentEncodedQuery = escaped
            }
            guard let endpoint = parts?.url else { throw ClientError("Invalid mail filter.") }
            url = endpoint
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        let credential = bearer ?? token
        if !credential.isEmpty { request.setValue("Bearer " + credential, forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        return request
    }

    func request<Response: Decodable & Sendable>(_ route: [String], _ method: String = "GET",
        body: Data? = nil, query: [URLQueryItem] = [], bearer: String? = nil) async throws -> Response {
        let urlRequest = try buildRequest(route, method, body: body, query: query, bearer: bearer)
        return try await send(urlRequest, via: NoRedirect.session, push: route.first == "push" && method == "PUT")
    }

    private func send<Response: Decodable & Sendable>(_ request: URLRequest, via session: URLSession,
                                                        push: Bool) async throws -> Response {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ClientError("Unexpected service response.") }
        guard 200..<300 ~= http.statusCode else {
            if http.statusCode == 401 || http.statusCode == 403 { throw AccessDenied() }
            if push {
                #if os(macOS)
                if request.httpMethod == "GET" {
                    if http.statusCode == 400 { throw LivePollError.invalidCursor }
                    if http.statusCode == 429 { throw LivePollError.alreadyPolling }
                }
                #endif
                if http.statusCode == 404 { throw PushUnavailable.unsupported }
                if http.statusCode == 503 { throw PushUnavailable.disabled }
            }
            let reason = try? JSONDecoder().decode([String: String].self, from: data)["error"]
            throw ClientError(reason ?? "Request failed (HTTP \(http.statusCode)).")
        }
        if http.statusCode == 204 {
            if let empty = EmptyResponse() as? Response { return empty }
            if let empty = Ignored() as? Response { return empty }
        }
        do {
            return try Self.decoder().decode(Response.self, from: data)
        } catch {
            throw ClientError("Unexpected response from \(base.host ?? "the service"). Check the address and service version.")
        }
    }

    private struct EmptyResponse: Decodable, Sendable {}

    struct PushRegistration: Encodable, Sendable {
        let platform = "apns"
        let token: String
        let sandbox: Bool?
        init(token: Data, sandbox: Bool) {
            self.token = token.map { String(format: "%02x", $0) }.joined()
            self.sandbox = sandbox ? true : nil
        }
    }

    private func register(id: UUID, body: Data) async throws {
        struct Result: Decodable { let registered: Bool }
        let result: Result = try await request(["push", id.uuidString.lowercased()], "PUT", body: body)
        guard result.registered else { throw ClientError("The relay couldn’t enable notifications.") }
    }

    func registerPush(id: UUID, token: Data, sandbox: Bool) async throws {
        let body = try JSONEncoder().encode(PushRegistration(token: token, sandbox: sandbox))
        try await register(id: id, body: body)
    }

    #if os(macOS)
    func registerLive(id: UUID) async throws {
        try await register(id: id, body: JSONEncoder().encode(["platform": "live"]))
    }

    func liveRequest(id: UUID, after: String?) throws -> URLRequest {
        let query = after.map { [URLQueryItem(name: "after", value: $0)] } ?? []
        var request = try buildRequest(["push", id.uuidString.lowercased(), "events"], query: query)
        request.timeoutInterval = 25
        return request
    }

    func events(id: UUID, after: String?) async throws -> LiveEvents {
        try await send(liveRequest(id: id, after: after), via: NoRedirect.longPoll, push: true)
    }
    #endif

    func removePush(id: UUID) async throws {
        let _: EmptyResponse = try await request(["push", id.uuidString.lowercased()], "DELETE")
    }

    func status(includeProjects: Bool = false, previous: ServiceStatus? = nil) async throws -> ServiceStatus {
        var query = includeProjects ? [URLQueryItem(name: "projects", value: "1")] : []
        if includeProjects, let revision = previous?.projectRevision, !revision.isEmpty,
           previous?.projects != nil, previous?.projectSettings != nil {
            query.append(URLQueryItem(name: "projectRevision", value: revision))
        }
        var status: ServiceStatus = try await request(["status"], query: query)
        if includeProjects, status.projects == nil, let revision = status.projectRevision,
           !revision.isEmpty, revision == previous?.projectRevision {
            status.projects = previous?.projects
            status.projectAssignments = previous?.projectAssignments
            status.projectSettings = previous?.projectSettings
        }
        return status
    }

    func editProject(name: String, senders: [String], previous: [String]?, remove: Bool = false) async throws -> [String: [String]] {
        try await editProjectSettings(name: name, senders: senders, previous: previous, remove: remove,
                                      settings: nil, previousSettings: nil).projects
    }

    func editProjectSettings(name: String, senders: [String], previous: [String]?, remove: Bool,
                             settings: ProjectOptions?, previousSettings: ProjectOptions?) async throws -> ProjectCatalog {
        struct Edit: Encodable {
            let name: String
            let senders: [String]
            let previous: [String]?
            let remove: Bool
            let settings: ProjectOptions?
            let previousSettings: ProjectOptions?
        }
        let edit = Edit(name: name, senders: senders, previous: previous, remove: remove,
                        settings: settings, previousSettings: previousSettings)
        return try await request(["projects"], "PUT", body: JSONEncoder().encode(edit))
    }

    #if os(macOS)
    func assignment(_ input: AssignmentRequest) async throws -> AssignmentPreview {
        try await request(["projects", "assign"], "POST", body: JSONEncoder().encode(input))
    }
    #endif

    func projectAction(_ action: ProjectAction, name: String, ids: [String] = []) async throws -> [String] {
        struct Operation: Encodable {
            let action: ProjectAction
            let name: String
            let ids: [String]
        }
        struct Result: Decodable { let ids: [String]? }
        let body = try JSONEncoder().encode(Operation(action: action, name: name, ids: ids))
        let result: Result = try await request(["projects", "action"], "POST", body: body)
        return result.ids ?? []
    }

    func inbox(filters: [URLQueryItem] = [], limit: Int = 500) async throws -> [Message] {
        struct List: Decodable { let messages: [Message]? }
        let list: List = try await request(["messages"], query: filters + [URLQueryItem(name: "limit", value: String(limit))])
        return list.messages ?? []
    }

    func comparison(for selected: Message) async throws -> Comparison {
        guard selected.hasRun, !selected.experiment.isEmpty else {
            throw ClientError("Open a message captured in a run with an experiment name.")
        }
        // Query each variant independently. A duplicate outside the 500 newest
        // messages must still block a comparison.
        let scope = [
            URLQueryItem(name: "project", value: selected.project),
            URLQueryItem(name: "run", value: selected.run),
            URLQueryItem(name: "experiment", value: selected.experiment)
        ]
        async let first = inbox(filters: scope + [URLQueryItem(name: "tag", value: "variant-a")], limit: 2)
        async let second = inbox(filters: scope + [URLQueryItem(name: "tag", value: "variant-b")], limit: 2)
        let combined = try await first + second
        var ids = Set<String>()
        let summaries = try Comparison.pair(for: selected, in: combined.filter { ids.insert($0.id).inserted })
        async let a = message(summaries.a.id)
        async let b = message(summaries.b.id)
        let loaded = try await Comparison(a: a, b: b)
        guard loaded.a.labels == summaries.a.labels, loaded.b.labels == summaries.b.labels else {
            throw ClientError("Tags changed while loading the messages. Try the comparison again.")
        }
        return loaded
    }

    func message(_ id: String) async throws -> Message { try await request(["messages", id]) }

    func previewImages(_ id: String, hosts: [String]) async throws -> ImagePreview {
        try await request(["messages", id, "images"], "POST", body: JSONEncoder().encode(["hosts": hosts]))
    }

    func replaceTags(for id: String, tags: [String]) async throws -> Message {
        try await request(["messages", id], "PATCH", body: JSONEncoder().encode(["tags": tags]))
    }

    func requestWebbuildr(name: String) async throws -> PairRequest {
        struct Start: Encodable { let name: String; let role = "reader"; let webbuildr = true }
        return try await request(["pair"], "POST", body: JSONEncoder().encode(Start(name: name)))
    }

    func requestReader(name: String) async throws -> PairRequest {
        try await request(["pair"], "POST", body: JSONEncoder().encode(["role": "reader", "name": name]))
    }

    func requestUpload(to relay: URL, name: String) async throws -> PairRequest {
        try await request(["listener", "pair"], "POST", body: JSONEncoder().encode(["url": relay.absoluteString, "name": name]))
    }

    func setUploads(enabled: Bool) async throws {
        let _: [String: Bool] = try await request(["listener", "uploads"], "PUT", body: JSONEncoder().encode(["enabled": enabled]))
    }

    func stopUploads() async throws {
        let _: [String: Bool] = try await request(["listener", "pair"], "DELETE")
    }

    func waitForApproval(_ pairing: PairRequest) async throws -> String {
        struct Poll: Decodable { let state: String; let token: String? }
        guard let secret = pairing.secret, !secret.isEmpty else { throw ClientError("The pairing request is incomplete. Start again.") }
        let deadline = ContinuousClock.now.advanced(by: .seconds(pairing.signIn == nil ? 120 : 600))
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .seconds(2))
            let poll: Poll = try await request(["pair", pairing.id], bearer: secret)
            if poll.state == "approved", let token = poll.token, !token.isEmpty { return token }
            guard poll.state == "pending" else { break }
        }
        throw ClientError("Pairing expired. Request a new code.")
    }

    func pendingRequests() async throws -> [PairRequest] {
        struct Requests: Decodable { let requests: [PairRequest]? }
        let response: Requests = try await request(["pair"])
        return response.requests ?? []
    }

    func approve(_ pairing: PairRequest) async throws {
        let _: [String: Bool] = try await request(["pair", pairing.id, "approve"], "POST", body: Data("{}".utf8))
    }
}

struct AccessDenied: LocalizedError {
    var errorDescription: String? { "Access denied. Check the connection or pair again." }
}

enum PushUnavailable: LocalizedError {
    case unsupported, disabled

    var errorDescription: String? {
        switch self {
        case .unsupported: "This relay needs an update for live notifications."
        case .disabled: "Notifications aren’t configured on this relay."
        }
    }
}

extension ServiceStatus {
    // Pairing IDs are scoped to the relay. Only the local listener can tell
    // this reader which uploader belongs to the same Mac.
    func localUploader(for listener: ServiceStatus, relay: URL) -> StationStatus? {
        guard mode == "relay", listener.mode == "listener",
              let origin = listener.relayURL.flatMap(URL.init(string:)),
              origin.scheme == relay.scheme, origin.host()?.lowercased() == relay.host()?.lowercased(),
              origin.port == relay.port,
              let state = listener.relayState, ["connecting", "connected", "offline", "paused"].contains(state),
              let stations = workstations else { return nil }
        if let id = listener.uploaderID, !id.isEmpty {
            return stations.first { $0.id == id }
        }
        // Legacy pairings learn their ID on the first updated heartbeat.
        // Only accept an unambiguous match to both local names until then.
        guard let reader = readers?.first(where: { $0.id == deviceID }) else { return nil }
        func hostName(_ name: String) -> String {
            var value = name.lowercased()
            if value.hasSuffix(".local") { value.removeLast(6) }
            return value.filter { $0 != "-" && $0 != " " }
        }
        let name = hostName(listener.name)
        guard !name.isEmpty, name == hostName(reader.name) else { return nil }
        let matching = stations.filter { hostName($0.name) == name }
        return matching.count == 1 ? matching.first : nil
    }
}
