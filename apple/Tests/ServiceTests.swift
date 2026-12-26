#if os(macOS)
import Foundation
import Testing
@testable import MailcatcherCore

private let executable = ProcessInfo.processInfo.environment["MCATCH_BINARY"]

private func launch(_ mode: String, directory: URL) throws -> (Process, Client) {
    let process = Process()
    let log = Pipe()
    process.executableURL = URL(filePath: try #require(executable))
    process.arguments = [mode, "--data-dir", directory.path, "--http", "127.0.0.1:0", "--name", "Test Mac"]
    if mode == "serve" { process.arguments?.append(contentsOf: ["--smtp", "127.0.0.1:0"]) }
    process.standardError = log
    try process.run()
    do {
        let report = String(decoding: log.fileHandleForReading.availableData, as: UTF8.self)
        let address = try #require(report.split(separator: "\n").first?.split(separator: " ").last)
        let token = try String(contentsOf: directory.appending(path: "owner.token"), encoding: .utf8)
        return (process, try Client(server: String(address), token: token))
    } catch {
        if process.isRunning { process.terminate() }
        throw error
    }
}

private func send(to smtp: String, in directory: URL, variant: String = "variant-a") throws {
    let email = """
    From: Studio <studio@example.test>
    To: Alex <alex@example.test>
    Subject: Your booking
    Date: Thu, 24 Dec 2026 10:45:00 +0000
    Message-ID: <booking@example.test>
    X-Mailcatcher-Project: Studio
    X-Mailcatcher-Tags: Checkout, \(variant)
    X-Mailcatcher-Experiment: receipts
    Content-Type: text/html; charset=utf-8

    <p>Booking ST-1024</p><a href="http://localhost:3000/open">Open</a>

    """
    let path = directory.appending(path: "booking.eml")
    try email.replacingOccurrences(of: "\n", with: "\r\n").write(to: path, atomically: true, encoding: .utf8)
    let sender = Process()
    sender.executableURL = URL(filePath: "/usr/bin/curl")
    sender.arguments = ["--disable", "--silent", "--show-error", "--max-time", "5", "--noproxy", "*",
                        "--url", "smtp://" + smtp, "--mail-from", "studio@example.test",
                        "--mail-rcpt", "alex@example.test", "--upload-file", path.path]
    try sender.run()
    sender.waitUntilExit()
    try #require(sender.terminationStatus == 0)
}

@Test(.enabled(if: executable != nil, "Set MCATCH_BINARY to a local build to run this integration test."))
func pairAndReadFromSleepingWorkstation() async throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let (listenerProcess, local) = try launch("serve", directory: directory.appending(path: "listener"))
    defer { if listenerProcess.isRunning { listenerProcess.terminate(); listenerProcess.waitUntilExit() } }
    let (relayProcess, owner) = try launch("relay", directory: directory.appending(path: "relay"))
    defer { if relayProcess.isRunning { relayProcess.terminate(); relayProcess.waitUntilExit() } }

    let viewer = try Client(server: local.base.absoluteString)
    let request = try await viewer.requestReader(name: "System reader")
    try await local.approve(request)
    async let localToken = viewer.waitForApproval(request)

    let unpaired = try Client(server: owner.base.absoluteString)
    let reader = try await unpaired.requestReader(name: "My phone")
    let readerPending = try await owner.pendingRequests()
    let approval = try #require(readerPending.first { $0.id == reader.id && $0.code == reader.code && $0.role == "reader" })
    try await owner.approve(approval)
    let token = try await unpaired.waitForApproval(reader)
    let phone = try Client(server: owner.base.absoluteString, token: token)

    let localReader = try await Client(server: local.base.absoluteString, token: localToken)
    let listenerStatus = try await localReader.status()
    #expect(listenerStatus.mode == "listener")
    await #expect(throws: AccessDenied.self) { try await localReader.requestUpload(to: owner.base, name: "Local reader") }
    let smtp = listenerStatus.smtp
    try send(to: #require(smtp), in: directory)
    let summary = try await local.inbox().first
    let id = try #require(summary?.id)
    #expect(summary?.html.isEmpty == true)
    #expect(summary?.labels == ["checkout", "variant-a"])
    #expect(summary?.project == "Studio")
    let detail = try await localReader.message(id)
    #expect(detail.reference == "ST-1024")
    #expect(!detail.html.contains("href"))
    #expect(detail.addresses == ["http://localhost:3000/open"])
    #expect(detail.issues.contains { $0.rule == "mime.no_plain_text" })
    #expect(detail.issues.contains { $0.rule == "link.localhost" })
    let tagged = try await local.replaceTags(for: id, tags: ["checkout", "green"])
    #expect(tagged.labels == ["checkout", "green"])
    #expect(tagged.source == detail.source)

    // Pairing a reader alone must leave local-only captures on this Mac.
    let beforeUpload = try await phone.inbox()
    #expect(beforeUpload.isEmpty)
    #expect(listenerStatus.relayState == "off")
    let uploader = try await local.requestUpload(to: owner.base, name: "Test Mac")
    let uploadRequests = try await phone.pendingRequests()
    let uploadApproval = try #require(uploadRequests.first { $0.id == uploader.id && $0.code == uploader.code && $0.role == "uploader" })
    try await phone.approve(uploadApproval)
    for _ in 0..<50 {
        if try await phone.inbox().first?.id == id { break }
        try await Task.sleep(for: .milliseconds(200))
    }
    let connected = try await local.status()
    #expect(connected.relayURL == owner.base.absoluteString)
    #expect(connected.expiredUploads == 0)
    await #expect(throws: AccessDenied.self) { try await localReader.stopUploads() }
    try await local.stopUploads()
    let stopped = try await local.status()
    #expect(stopped.relayState == "off")
    listenerProcess.terminate()
    listenerProcess.waitUntilExit()
    let installation = UUID()
    let target = try #require(AlertTarget(userInfo: [
        "installationId": installation.uuidString, "messageId": id
    ], isPush: true))
    let (remote, _) = try await target.resolve(installation: installation, listener: nil, relay: phone)
    #expect(remote.id == id)
    #expect(remote.labels == tagged.labels)
    #expect(remote.source == detail.source)
    #expect(remote.workstation == "Test Mac")
}

@Test(.enabled(if: executable != nil, "Set MCATCH_BINARY to a local build to run this integration test."))
func compareCapturedVariants() async throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let (process, listener) = try launch("serve", directory: directory.appending(path: "listener"))
    defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }

    struct Run: Decodable { let smtpPort: Int }
    var request = URLRequest(url: listener.base.appending(path: "v1/runs"))
    request.httpMethod = "POST"
    request.httpBody = try JSONEncoder().encode(["project": "Project A+B", "name": "Variant test"])
    let (data, _) = try await URLSession.shared.data(for: request)
    let run = try JSONDecoder().decode(Run.self, from: data)
    let smtp = "127.0.0.1:\(run.smtpPort)"
    try send(to: smtp, in: directory)
    try send(to: smtp, in: directory, variant: "variant-b")
    let summaries = try await listener.inbox()
    let selected = try #require(summaries.first)
    let pair = try await listener.comparison(for: selected)
    #expect(pair.a.id != pair.b.id)
    #expect(pair.a.labels.contains("variant-a"))
    #expect(pair.b.labels.contains("variant-b"))
    #expect(pair.a.reference == "ST-1024")
    try send(to: smtp, in: directory, variant: "variant-b")
    await #expect(throws: ClientError.self) { try await listener.comparison(for: selected) }
}
@Test(.enabled(if: executable != nil, "Set MCATCH_BINARY to run with a local relay."))
func notificationsFallBackWithoutWebbuildr() async throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    let fm = FileManager.default
    try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: directory) }
    let (process, client) = try launch("relay", directory: directory)
    defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
    let uuid = UUID()
    let device = Data(0..<32)
    await #expect(throws: PushUnavailable.disabled) { try await client.registerPush(id: uuid, token: device, sandbox: false) }
    await #expect(throws: PushUnavailable.disabled) { try await client.registerPush(id: uuid, token: device, sandbox: true) }
    await #expect(throws: PushUnavailable.disabled) { try await client.registerLive(id: uuid) }
    try await client.removePush(id: uuid)
    try await client.removePush(id: uuid)
}
#endif
