#if os(macOS)
import CryptoKit
import Foundation
import Network
import Security

// Mailcatcher as a client of an agent's own MCP server, such as T3 Code.
// Nothing here runs until someone clicks Connect or Send.

enum AgentError: LocalizedError, Equatable {
    /// The sign-in ended. Ask again and keep what the person wrote.
    case signInAgain
    /// The request may have arrived. Sending it twice could start two threads.
    case noAnswer
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .signInAgain: "Your sign-in has ended. Connect again to send this."
        case .noAnswer: "T3 Code didn’t answer in time. Look there before you send this again."
        case .failed(let reason): reason
        }
    }
}

// MARK: Secrets

/// Where tokens and provider keys live. Tests and scenes keep them in memory.
protocol SecretStore: Sendable {
    func read(_ name: String) throws -> Data?
    func write(_ data: Data, _ name: String) throws
    func erase(_ name: String) throws
}

struct KeychainSecrets: SecretStore {
    private func lookup(_ name: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.spiritdevs.Mailcatcher.agents",
         kSecAttrAccount as String: name + (ProcessInfo.processInfo.environment["MAILCATCHER_DATA_DIR"] ?? "")]
    }

    func read(_ name: String) throws -> Data? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup(name).merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw AgentError.failed("Unlock your Mac to read this from Keychain.") }
        return data
    }

    func write(_ data: Data, _ name: String) throws {
        let values: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(lookup(name) as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(lookup(name).merging(values) { $1 } as CFDictionary, nil) }
        guard status == errSecSuccess else { throw AgentError.failed("Couldn’t save this in Keychain.") }
    }

    func erase(_ name: String) throws {
        let status = SecItemDelete(lookup(name) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw AgentError.failed("Couldn’t remove this from Keychain.") }
    }
}

final class MemorySecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func read(_ name: String) -> Data? { lock.withLock { values[name] } }
    func write(_ data: Data, _ name: String) { lock.withLock { values[name] = data } }
    func erase(_ name: String) { lock.withLock { values[name] = nil } }
}

// MARK: Address and transport

/// HTTPS anywhere, or plain HTTP on this Mac only.
struct AgentOrigin: Hashable, Codable, Sendable {
    let text: String

    init(_ address: String) throws {
        var value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.contains("://") { value = "https://" + value }
        guard let url = LinkTarget.webURL(value), url.query == nil, url.fragment == nil, ["", "/", "/mcp", "/mcp/"].contains(url.path),
              let origin = Self.origin(of: url), url.scheme?.lowercased() == "https" || LinkTarget.isLoopback(url) else {
            throw AgentError.failed("Enter an HTTPS address, or one on this Mac such as http://127.0.0.1:3773.")
        }
        text = origin
    }

    static func origin(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host()?.lowercased() else { return nil }
        let standard = scheme == "https" ? 443 : 80
        let name = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(scheme)://\(name)" + (url.port.map { $0 == standard ? "" : ":\($0)" } ?? "")
    }

    func owns(_ url: URL) -> Bool { url.user == nil && url.password == nil && Self.origin(of: url) == text }
    func at(_ path: String) -> URL { URL(string: text + path)! }
    var mcp: URL { at("/mcp") }
}

/// Requests with no cookies, cache or redirects, and a limit on each reply.
struct AgentHTTP: Sendable {
    private final class Refuse: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
    }
    static let shared = AgentHTTP(timeout: 30)
    private let session: URLSession

    init(timeout: TimeInterval) {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout * 2
        session = URLSession(configuration: config, delegate: Refuse(), delegateQueue: nil)
    }

    /// Reads the whole reply. For an event stream, hands each event to `event`
    /// and stops as soon as it returns true, even if the server keeps going.
    func send(_ request: URLRequest, limit: Int, event: (@Sendable (Data) throws -> Bool)? = nil) async throws -> (Data, HTTPURLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw AgentError.failed("Unexpected reply.") }
        let tooBig = AgentError.failed("The reply was larger than Mailcatcher accepts.")
        guard http.expectedContentLength <= Int64(limit) else { throw tooBig }
        let streaming = event != nil && http.mimeType == "text/event-stream"
        var body = Data(), line = Data(), data = Data(), total = 0
        for try await byte in bytes {
            total += 1
            guard total <= limit else { throw tooBig }
            guard streaming else { body.append(byte); continue }
            guard byte == 10 else { line.append(byte); continue }
            if line.last == 13 { line.removeLast() }
            if line.isEmpty {
                if !data.isEmpty, try event?(data) == true { return (data, http) }
                data.removeAll()
            } else if line.starts(with: Data("data:".utf8)) {
                if !data.isEmpty { data.append(10) }
                data.append(line.dropFirst(line.dropFirst(5).first == 32 ? 6 : 5))
            }
            line.removeAll()
        }
        if streaming, !data.isEmpty { _ = try event?(data) }
        return (body, http)
    }

    func json<Value: Decodable>(_ request: URLRequest, _ failure: String) async throws -> Value {
        let (data, http) = try await send(request, limit: 256 << 10)
        guard 200..<300 ~= http.statusCode, let value = try? JSONDecoder().decode(Value.self, from: data) else { throw AgentError.failed(failure) }
        return value
    }
}

// MARK: Sign-in

/// A token for one origin. It is never sent anywhere else.
struct AgentGrant: Codable, Equatable, Sendable {
    let origin: AgentOrigin
    let client: String
    let token: String
    let expires: Date?
    let revoke: URL?

    var live: Bool { expires.map { $0 > .now.addingTimeInterval(20) } ?? true }
}

/// OAuth 2.1 with discovery, dynamic registration and PKCE.
struct AgentSignIn: Sendable {
    let origin: AgentOrigin
    var http = AgentHTTP.shared
    var scopes = ["orchestration:read", "orchestration:operate"]
    var wait: Duration = .seconds(300)

    private struct Resource: Decodable {
        let resource: String
        let authorization_servers: [String]?
        let scopes_supported: [String]?
        let resource_name: String?
    }

    struct Server: Decodable, Sendable {
        let issuer: String
        let authorization_endpoint: URL
        let token_endpoint: URL
        let registration_endpoint: URL?
        let revocation_endpoint: URL?
        let code_challenge_methods_supported: [String]?
        let authorization_response_iss_parameter_supported: Bool?
    }

    /// Only public metadata. Used to see whether something answers there.
    func discover() async throws -> (name: String, server: Server) {
        let missing = "Nothing there offers a sign-in for agents. Check the address."
        let found: Resource
        do { found = try await http.json(URLRequest(url: origin.at("/.well-known/oauth-protected-resource/mcp")), missing) }
        catch is AgentError { found = try await http.json(URLRequest(url: origin.at("/.well-known/oauth-protected-resource")), missing) }
        guard found.resource == origin.mcp.absoluteString else {
            let other = URL(string: found.resource).flatMap(AgentOrigin.origin(of:)) ?? "another address"
            throw AgentError.failed("This server calls itself \(other). Use that address.")
        }
        // Every address must stay on the origin the person typed.
        guard let issuer = found.authorization_servers?.first, let url = URL(string: issuer), origin.owns(url), ["", "/"].contains(url.path) else {
            throw AgentError.failed("This server signs in through a different address, so Mailcatcher stopped.")
        }
        if let offered = found.scopes_supported, !Set(scopes).isSubset(of: offered) {
            throw AgentError.failed("This server doesn’t let agents start threads. Update it and try again.")
        }
        let server: Server = try await http.json(URLRequest(url: origin.at("/.well-known/oauth-authorization-server")), missing)
        guard server.issuer == issuer else { throw AgentError.failed("The sign-in server doesn’t match this address, so Mailcatcher stopped.") }
        let addresses = [server.authorization_endpoint, server.token_endpoint] + [server.registration_endpoint, server.revocation_endpoint].compactMap { $0 }
        guard addresses.allSatisfy(origin.owns) else { throw AgentError.failed("This server signs in through a different address, so Mailcatcher stopped.") }
        guard server.code_challenge_methods_supported?.contains("S256") == true else { throw AgentError.failed("This server’s sign-in is too old for Mailcatcher.") }
        return (found.resource_name ?? "T3 Code", server)
    }

    func run(open: @escaping @Sendable (URL) async -> Void) async throws -> AgentGrant {
        let (_, server) = try await discover()
        guard let register = server.registration_endpoint else { throw AgentError.failed("This server doesn’t accept new apps.") }
        let state = Self.random(), verifier = Self.random()
        let listener = try await LoopbackReply.start { Self.accepts($0, state: state, server: server) }
        defer { listener.stop() }
        let redirect = "http://127.0.0.1:\(listener.port)/callback"

        struct Registration: Encodable {
            let client_name = "Mailcatcher"
            let redirect_uris: [String]
            let grant_types = ["authorization_code"]
            let response_types = ["code"]
            let token_endpoint_auth_method = "none"
            let scope: String
        }
        struct Registered: Decodable { let client_id: String }
        var request = URLRequest(url: register)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Registration(redirect_uris: [redirect], scope: scopes.joined(separator: " ")))
        let client: Registered = try await http.json(request, "This server didn’t accept Mailcatcher.")

        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        var page = URLComponents(url: server.authorization_endpoint, resolvingAgainstBaseURL: false)!
        page.queryItems = (page.queryItems ?? []) + [
            .init(name: "response_type", value: "code"), .init(name: "client_id", value: client.client_id),
            .init(name: "redirect_uri", value: redirect), .init(name: "scope", value: scopes.joined(separator: " ")),
            .init(name: "state", value: state), .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"), .init(name: "resource", value: origin.mcp.absoluteString)
        ]
        await open(page.url!)

        let reply = try await listener.reply(within: wait)
        guard reply["state"] == state else { throw AgentError.failed("That sign-in reply wasn’t for this request. Try again.") }
        guard Self.issued(reply, by: server) else { throw AgentError.failed("That sign-in reply came from a different server. Try again.") }
        if let problem = reply["error"] { throw AgentError.failed(problem == "access_denied" ? "You didn’t allow Mailcatcher." : "The sign-in didn’t finish. Try again.") }
        guard let code = reply["code"], !code.isEmpty else { throw AgentError.failed("The sign-in didn’t finish. Try again.") }

        struct Token: Decodable { let access_token: String; let token_type: String; let expires_in: Double?; let scope: String? }
        let token: Token = try await http.json(Self.form(server.token_endpoint, [
            "grant_type": "authorization_code", "code": code, "redirect_uri": redirect, "client_id": client.client_id,
            "code_verifier": verifier, "resource": origin.mcp.absoluteString
        ]), "The sign-in code wasn’t accepted. Try again.")
        guard token.token_type.lowercased() == "bearer", 1...8192 ~= token.access_token.utf8.count,
              token.access_token.utf8.allSatisfy({ 33...126 ~= $0 }) else { throw AgentError.failed("The server returned a token Mailcatcher can’t use.") }
        if let granted = token.scope, !Set(scopes).isSubset(of: Set(granted.split(separator: " ").map(String.init))) {
            throw AgentError.failed("Mailcatcher needs to read projects and start threads. Allow both.")
        }
        return AgentGrant(origin: origin, client: client.client_id, token: token.access_token,
                          expires: token.expires_in.map { .now.addingTimeInterval($0) }, revoke: server.revocation_endpoint)
    }

    /// Best effort. The app forgets the token whatever the server says.
    static func revoke(_ grant: AgentGrant, http: AgentHTTP = .shared) async {
        guard let url = grant.revoke, grant.origin.owns(url) else { return }
        _ = try? await http.send(form(url, ["token": grant.token, "token_type_hint": "access_token", "client_id": grant.client]), limit: 64 << 10)
    }

    private static func issued(_ reply: [String: String], by server: Server) -> Bool {
        guard let issuer = reply["iss"] else { return server.authorization_response_iss_parameter_supported != true }
        return issuer == server.issuer
    }

    private static func accepts(_ reply: [String: String], state: String, server: Server) -> Bool {
        reply["state"] == state && issued(reply, by: server) && reply["code"]?.isEmpty == false && reply["error"] == nil
    }

    private static func form(_ url: URL, _ fields: [String: String]) -> URLRequest {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(fields.sorted { $0.key < $1.key }
            .map { $0.key + "=" + ($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "") }.joined(separator: "&").utf8)
        return request
    }

    private static func random() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.base64URL
    }
}

private extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// Waits on a random loopback port for one browser redirect, answers with a
/// plain page and closes. State lives on its own queue.
final class LoopbackReply: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "Mailcatcher.sign-in")
    private let accepts: @Sendable ([String: String]) -> Bool
    private var result: Result<[String: String], Error>?
    private var waiting: CheckedContinuation<[String: String], Error>?
    private var opening: CheckedContinuation<Void, Error>?
    private(set) var port: UInt16 = 0

    private init(_ accepts: @escaping @Sendable ([String: String]) -> Bool) throws {
        let options = NWParameters.tcp
        options.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: options)
        self.accepts = accepts
    }

    static func start(_ accepts: @escaping @Sendable ([String: String]) -> Bool) async throws -> LoopbackReply {
        let catcher = try LoopbackReply(accepts)
        try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, Error>) in
            catcher.opening = ready
            catcher.listener.stateUpdateHandler = { state in
                switch state {
                case .ready: catcher.port = catcher.listener.port?.rawValue ?? 0; catcher.opened(nil)
                case .failed, .cancelled: catcher.opened(AgentError.failed("Couldn’t open a port for the sign-in."))
                default: break
                }
            }
            catcher.listener.newConnectionHandler = { connection in
                connection.start(queue: catcher.queue)
                catcher.read(connection, Data())
            }
            catcher.listener.start(queue: catcher.queue)
        }
        return catcher
    }

    func stop() { listener.cancel(); queue.async { self.finish(.failure(CancellationError())) } }

    func reply(within limit: Duration) async throws -> [String: String] {
        let timer = Task { [weak self] in
            try await Task.sleep(for: limit)
            self?.queue.async { [weak self] in self?.finish(.failure(AgentError.failed("The sign-in took too long. Try again."))) }
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { next in
                queue.async { if let result = self.result { next.resume(with: result) } else { self.waiting = next } }
            }
        } onCancel: { stop() }
    }

    private func opened(_ problem: AgentError?) {
        if let problem { opening?.resume(throwing: problem) } else { opening?.resume() }
        opening = nil
    }

    private func finish(_ value: Result<[String: String], Error>) {
        guard result == nil else { return }
        result = value
        waiting?.resume(with: value)
        waiting = nil
    }

    private func read(_ connection: NWConnection, _ earlier: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, ended, error in
            let request = earlier + (data ?? Data())
            if request.range(of: Data("\r\n\r\n".utf8)) != nil { self.answer(connection, String(decoding: request, as: UTF8.self)) }
            else if ended || error != nil || request.count > 16384 { connection.cancel() }
            else { self.read(connection, request) }
        }
    }

    private func answer(_ connection: NWConnection, _ request: String) {
        let lines = request.components(separatedBy: "\r\n"), first = lines[0].split(separator: " ")
        // The Host check stops a web page from reaching this port by name.
        let host = lines.first { $0.lowercased().hasPrefix("host:") }?.dropFirst(5).trimmingCharacters(in: .whitespaces)
        guard result == nil, first.count == 3, first[0] == "GET", host == "127.0.0.1:\(port)",
              let parts = URLComponents(string: String(first[1])), parts.path == "/callback" else {
            return send(connection, "404 Not Found", "Nothing here.")
        }
        var fields: [String: String] = [:]
        for item in parts.queryItems ?? [] {
            guard fields[item.name] == nil else { fields = [:]; break }
            fields[item.name] = item.value ?? ""
        }
        let good = accepts(fields)
        send(connection, "200 OK", good ? "Mailcatcher is connected. You can close this page." : "The sign-in didn’t finish. Go back to Mailcatcher and try again.")
        listener.cancel()
        finish(.success(fields))
    }

    private func send(_ connection: NWConnection, _ status: String, _ words: String) {
        let page = "<!doctype html><meta charset=utf-8><title>Mailcatcher</title><meta name=color-scheme content=\"light dark\"><p style=\"font:17px -apple-system;text-align:center;margin-top:20vh\">\(words)</p>"
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(page.utf8.count)\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'none'; style-src 'unsafe-inline'\r\nConnection: close\r\n\r\n"
        connection.send(content: Data((head + page).utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}

// MARK: MCP

enum JSONValue: Codable, Equatable, Sendable {
    case null, bool(Bool), number(Double), string(String), array([JSONValue]), object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let known = try? value.decode(Bool.self) { self = .bool(known) }
        else if let known = try? value.decode(Double.self) { self = .number(known) }
        else if let known = try? value.decode(String.self) { self = .string(known) }
        else if let known = try? value.decode([JSONValue].self) { self = .array(known) }
        else { self = .object(try value.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var target = encoder.singleValueContainer()
        switch self {
        case .null: try target.encodeNil()
        case .bool(let value): try target.encode(value)
        case .number(let value): if let whole = Int(exactly: value) { try target.encode(whole) } else { try target.encode(value) }
        case .string(let value): try target.encode(value)
        case .array(let value): try target.encode(value)
        case .object(let value): try target.encode(value)
        }
    }

    subscript(_ key: String) -> JSONValue? { if case .object(let fields) = self { fields[key] } else { nil } }
    var string: String? { if case .string(let value) = self { value } else { nil } }
    var list: [JSONValue]? { if case .array(let value) = self { value } else { nil } }
}

private struct Envelope<Value: Decodable>: Decodable {
    struct Problem: Decodable { let message: String }
    let result: Value?
    let error: Problem?
}

private struct EnvelopeLabel: Decodable { let id: JSONValue?; let method: String? }

/// Streamable HTTP: one POST for each message, answered as JSON or as events.
actor MCPClient {
    struct Tool: Decodable, Sendable {
        struct Schema: Decodable, Sendable { let properties: [String: JSONValue]?; let required: [String]? }
        let name: String
        let inputSchema: Schema
        func takes(_ names: [String]) -> Bool {
            let known = Set(inputSchema.properties.map { Array($0.keys) } ?? [])
            return Set(names).isSubset(of: known) && Set(inputSchema.required ?? []).isSubset(of: names)
        }
    }

    static let versions = ["2025-11-25", "2025-06-18", "2025-03-26"]
    static let limit = 4 << 20
    let grant: AgentGrant
    private let http: AgentHTTP
    private var next = 0
    private var version: String?
    private var session: String?
    private var known: [Tool]?

    init(_ grant: AgentGrant, http: AgentHTTP = .shared) { self.grant = grant; self.http = http }

    func tools() async throws -> [Tool] {
        if let known { return known }
        struct Page: Decodable { let tools: [Tool]; let nextCursor: String? }
        var all: [Tool] = [], cursor: String?
        for _ in 0..<20 {
            let page: Page = try await ask("tools/list", cursor.map { .object(["cursor": .string($0)]) } ?? .object([:]))
            all += page.tools
            cursor = page.nextCursor
            if cursor == nil { break }
        }
        known = all
        return all
    }

    /// The tool's structured result, or its text read as JSON.
    func call(_ name: String, _ arguments: [String: JSONValue]) async throws -> JSONValue {
        let result: JSONValue = try await ask("tools/call", .object(["name": .string(name), "arguments": .object(arguments)]))
        let words = (result["content"]?.list ?? []).compactMap { $0["text"]?.string }.joined(separator: "\n")
        if result["isError"] == .bool(true) { throw AgentError.failed("T3 Code said: " + FixMessage.line(words, 180)) }
        if let data = result["structuredContent"], data != .null { return data }
        return (try? JSONDecoder().decode(JSONValue.self, from: Data(words.utf8))) ?? .string(words)
    }

    private func ask<Value: Decodable & Sendable>(_ method: String, _ params: JSONValue) async throws -> Value {
        if version == nil { try await begin() }
        return try await send(method, params)
    }

    private func begin() async throws {
        struct Hello: Decodable { let protocolVersion: String }
        let hello: Hello = try await send("initialize", .object([
            "protocolVersion": .string(Self.versions[0]), "capabilities": .object([:]),
            "clientInfo": .object(["name": .string("Mailcatcher"), "version": .string(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0")])
        ]))
        guard Self.versions.contains(hello.protocolVersion) else { throw AgentError.failed("This server speaks a version Mailcatcher doesn’t know. Update one of them.") }
        version = hello.protocolVersion
        let (_, reply) = try await http.send(request(["method": .string("notifications/initialized")]), limit: 64 << 10)
        try check(reply)
    }

    private func request(_ fields: [String: JSONValue]) throws -> URLRequest {
        guard grant.live else { throw AgentError.signInAgain }
        var request = URLRequest(url: grant.origin.mcp)
        request.httpMethod = "POST"
        request.setValue("Bearer " + grant.token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let version { request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
        if let session { request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id") }
        request.httpBody = try JSONEncoder().encode(JSONValue.object(fields.merging(["jsonrpc": .string("2.0")]) { $1 }))
        return request
    }

    private func check(_ http: HTTPURLResponse) throws {
        switch http.statusCode {
        case 200..<300: return
        case 401, 403: throw AgentError.signInAgain
        case 300..<400: throw AgentError.failed("This server tried to send Mailcatcher to another address, so it stopped.")
        default: throw AgentError.failed("T3 Code couldn’t do that (HTTP \(http.statusCode)).")
        }
    }

    private func send<Value: Decodable & Sendable>(_ method: String, _ params: JSONValue) async throws -> Value {
        next += 1
        let id = JSONValue.number(Double(next)), request = try request(["id": id, "method": .string(method), "params": params])
        // Notifications and progress may come first. Wait for our own reply.
        let ours: @Sendable (Data) -> Bool = { data in
            let label = try? JSONDecoder().decode(EnvelopeLabel.self, from: data)
            return label?.id == id && label?.method == nil
        }
        let data: Data, reply: HTTPURLResponse
        do { (data, reply) = try await http.send(request, limit: Self.limit, event: ours) }
        catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            if [.cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet].contains(error.code) { throw AgentError.failed("T3 Code isn’t answering at \(grant.origin.text).") }
            throw AgentError.noAnswer
        }
        try check(reply)
        if method == "initialize" { session = reply.value(forHTTPHeaderField: "Mcp-Session-Id") }
        guard ours(data), let envelope = try? JSONDecoder().decode(Envelope<Value>.self, from: data) else {
            throw AgentError.failed("T3 Code sent a reply Mailcatcher doesn’t understand.")
        }
        if let problem = envelope.error { throw AgentError.failed("T3 Code said: " + FixMessage.line(problem.message, 180)) }
        guard let result = envelope.result else { throw AgentError.failed("T3 Code sent a reply Mailcatcher doesn’t understand.") }
        return result
    }
}

// MARK: T3 Code

/// The two things Mailcatcher does in T3 Code: list projects, start a thread.
struct T3Code: Sendable {
    struct Project: Codable, Equatable, Identifiable, Sendable {
        let id: String
        let title: String
    }
    struct Thread: Equatable, Sendable {
        let id: String
        /// Only an address on T3 Code's own origin.
        let link: URL?
    }

    static let local = "http://127.0.0.1:3773"
    let client: MCPClient
    private let changed = AgentError.failed("T3 Code’s tools have changed. Update Mailcatcher to send to it again.")

    init(_ client: MCPClient) { self.client = client }

    private func tool(_ name: String, takes arguments: [String]) async throws -> MCPClient.Tool {
        guard let tool = try await client.tools().first(where: { $0.name == name }), tool.takes(arguments) else { throw changed }
        return tool
    }

    func projects() async throws -> [Project] {
        let tool = try await tool("t3_project_list", takes: []), pages = tool.inputSchema.properties?["cursor"] != nil
        var all: [Project] = [], cursor: JSONValue?
        for _ in 0..<20 {
            let page = try await client.call(tool.name, cursor.map { ["cursor": $0] } ?? [:])
            guard let list = page.list ?? page["projects"]?.list ?? page["items"]?.list else { throw changed }
            for item in list {
                guard let id = item["id"]?.string ?? item["projectId"]?.string, let title = item["title"]?.string ?? item["name"]?.string,
                      !all.contains(where: { $0.id == id }) else { continue }
                all.append(Project(id: id, title: FixMessage.line(title, 80)))
            }
            cursor = page["nextCursor"]
            if !pages || cursor == nil || cursor == .null || all.count > 500 { break }
        }
        return all
    }

    /// `request` names this attempt, so a retry can't start a second thread.
    func launch(_ project: String, title: String, message: String, request: String) async throws -> Thread {
        let tool = try await tool("t3_thread_launch", takes: ["projectId", "title", "message"])
        var arguments: [String: JSONValue] = ["projectId": .string(project), "title": .string(title), "message": .string(message)]
        if tool.inputSchema.properties?["clientRequestId"] != nil { arguments["clientRequestId"] = .string(request) }
        let reply = try await client.call(tool.name, arguments), thread = reply["thread"] ?? reply
        guard let id = thread["threadId"]?.string ?? thread["id"]?.string ?? reply["threadId"]?.string else {
            throw AgentError.failed("T3 Code took this but didn’t say which thread. Look there before you send it again.")
        }
        let words = [thread["url"], thread["link"], reply["url"], reply["link"]].compactMap { $0?.string }
        let link = words.lazy.compactMap { Self.page(in: $0, on: client.grant.origin) ?? Self.address(in: $0) }.first(where: client.grant.origin.owns)
        return Thread(id: id, link: link)
    }

    /// T3 Code names a thread `t3-thread://v2/ENVIRONMENT/THREAD`. Its web view
    /// shows the same thread at `/ENVIRONMENT/THREAD` on the address we signed in to.
    static func page(in text: String, on origin: AgentOrigin) -> URL? {
        guard let range = text.range(of: #"t3-thread://v2/[A-Za-z0-9._~%:-]+/[A-Za-z0-9._~%:-]+"#, options: .regularExpression) else { return nil }
        let parts = text[range].split(separator: "/").suffix(2)
        guard !parts.contains("."), !parts.contains("..") else { return nil }
        return URL(string: origin.text + "/" + parts.joined(separator: "/"))
    }

    /// One word for what the thread is doing, when T3 Code says.
    func state(of thread: String) async throws -> String? {
        let tool = try await tool("t3_thread_read", takes: ["threadId"])
        var arguments: [String: JSONValue] = ["threadId": .string(thread)]
        for (name, value) in ["limit": 1.0, "maxCharsPerItem": 1] where tool.inputSchema.properties?[name] != nil { arguments[name] = .number(value) }
        let reply = try await client.call(tool.name, arguments), thread = reply["thread"] ?? reply
        return (thread["status"]?.string ?? thread["state"]?.string).map { FixMessage.line($0, 24) }
    }

    /// The web address in a plain URL or a Markdown link.
    static func address(in text: String) -> URL? {
        guard let range = text.range(of: #"https?://[^\s)\]>"]+"#, options: .regularExpression) else { return nil }
        return LinkTarget.webURL(String(text[range]))
    }
}
#endif
