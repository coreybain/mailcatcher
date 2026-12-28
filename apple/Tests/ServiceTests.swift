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

private func send(to smtp: String, in directory: URL, variant: String = "variant-a", project: String = "Studio") throws {
    let email = """
    From: Studio <studio@example.test>
    To: Alex <alex@example.test>
    Subject: Your booking
    Date: Thu, 24 Dec 2026 10:45:00 +0000
    Message-ID: <booking@example.test>
    X-Mailcatcher-Project: \(project)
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
func projectsSortExistingAndIncomingMail() async throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: directory) }
    let (process, client) = try launch("serve", directory: directory)
    defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
    let status = try await client.status(includeProjects: true)
    #expect(status.projects == [:])
    let smtp = try #require(status.smtp)
    try send(to: smtp, in: directory, project: "")
    let initial = try await client.inbox()
    #expect(initial.first?.projectSender == "studio@example.test")
    let created = try await client.editProject(name: "Bookings", senders: [], previous: nil)
    #expect(created["Bookings"] == [])
    let saved = try await client.editProject(name: "Bookings", senders: ["studio@example.test"], previous: created["Bookings"])
    try send(to: smtp, in: directory, project: "")
    let feed = await Feed.updated(client, previous: Feed())
    #expect(feed.messages.map(\.project) == ["Bookings", "Bookings"])
    #expect(feed.status?.projects == saved)
    let removed = try await client.editProject(name: "Bookings", senders: [], previous: saved["Bookings"], remove: true)
    #expect(removed.isEmpty)
    let updated = try await client.inbox()
    #expect(updated.map(\.project) == ["Unsorted", "Unsorted"])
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
    #expect(connected.uploaderID == uploader.id)
    #expect(connected.canToggleUploads == true)
    #expect(listenerStatus.canToggleUploads == false)
    try await local.setUploads(enabled: false)
    let paused = try await local.status()
    #expect(paused.relayState == "paused")
    try await local.setUploads(enabled: true)
    let resumed = try await local.status()
    #expect(resumed.uploaderID == uploader.id)
    #expect(resumed.relayState != "paused")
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

@Test func webbuildrApprovalOnlyOpensTheMatchingRequest() throws {
    let id = "abcdefgh12345678912345"
    let valid = "https://login.example.test/signin/?request=" + id
    func challenge(_ url: String) -> PairRequest {
        PairRequest(id: id, code: "001234", name: nil, role: nil, secret: "local-only", signIn: url)
    }
    #expect(try challenge(valid).approvalURL().absoluteString == valid)
    for wrong in [valid.replacingOccurrences(of: "https", with: "http"),
                  valid + "&token=extra", valid + "#other", String(valid.dropLast()),
                  valid.replacingOccurrences(of: "login.", with: "user@login.")] {
        #expect(throws: ClientError.self) { try challenge(wrong).approvalURL() }
    }
}

@Test(.enabled(if: executable != nil, "Set MCATCH_BINARY to a local build."))
func webbuildrReaderShowsOnTheMap() async throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let config = directory.appending(path: "webbuildr-link.json")
    let key = Data(repeating: 0, count: 32).base64EncodedString().dropLast()
    try Data(#"{"key":"\#(key)","origin":"https://login.example.test"}"#.utf8).write(to: config)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
    let (process, admin) = try launch("relay", directory: directory)
    defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
    let guest = try Client(server: admin.base.absoluteString)
    let pair = try await guest.requestWebbuildr(name: "My Mac")
    #expect(try pair.approvalURL().host == "login.example.test")
    try await admin.approve(pair)
    let reader = try await Client(server: admin.base.absoluteString, token: guest.waitForApproval(pair))
    let status = try await reader.status()
    #expect(status.webbuildr == true)
    #expect(status.deviceID == pair.id)
    #expect(status.readers?.first?.name == "My Mac")
    #expect(status.readers?.first?.recent == true)
    #expect(status.workstations?.isEmpty == true)
}
#endif

#if os(macOS)
@Test(.enabled(if: executable != nil, "Needs a local service."))
func projectSettingsAndClearRoundTrip() async throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: directory) }
    let (process, client) = try launch("serve", directory: directory)
    defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
    let status = try await client.status(includeProjects: true)
    let smtp = try #require(status.smtp)
    #expect(status.projectSettings == [:])
    var options = ProjectOptions()
    options.displayName = "Billing"
    options.icon = "creditcard"
    options.domains = ["example.test"]
    options.autoTags = ["invoice"]
    let saved = try await client.editProjectSettings(name: "Studio", senders: [], previous: nil, remove: false,
                                                    settings: options, previousSettings: nil)
    #expect(saved.projectSettings?["Studio"] == options)
    let catalog = try await client.status(includeProjects: true)
    #expect(catalog.projectRevision?.isEmpty == false)
    try send(to: smtp, in: directory, project: "")
    try send(to: smtp, in: directory, project: "")
    let captures = try await client.inbox()
    #expect(captures.count == 2)
    #expect(captures.allSatisfy { $0.project == "Studio" && $0.labels.contains("invoice") })
    let first = try #require(captures.first?.id)
    _ = try await client.projectAction(.save, name: "Studio", ids: [first])
    let snapshot = try await client.projectAction(.preview, name: "Studio")
    #expect(snapshot.count == 1 && !snapshot.contains(first))
    try send(to: smtp, in: directory, project: "")
    let trashed = try await client.projectAction(.trash, name: "Studio", ids: snapshot)
    let after = try await client.status(includeProjects: true, previous: catalog)
    #expect(after.projectSettings == catalog.projectSettings)
    #expect(try await client.projectAction(.hidden, name: "Studio") == trashed)
    #expect(try await client.projectAction(.hidden, name: "Other").isEmpty)
    #expect(after.savedIDs == [first])
    #expect(after.trashedIDs == Set(trashed))
    #expect(try await client.projectAction(.list, name: "Studio").count == 2)
    _ = try await client.projectAction(.restore, name: "Studio", ids: trashed)
    #expect(try await client.inbox().count == 3)
    options.archived = true
    let modified = try await client.editProjectSettings(name: "Studio", senders: [], previous: [], remove: false,
        settings: options, previousSettings: saved.projectSettings?["Studio"])
    #expect(modified.projectSettings?["Studio"]?.archived == true)
    let fresh = try await client.status(includeProjects: true, previous: after)
    #expect(fresh.projectRevision != after.projectRevision)
    #expect(fresh.projectSettings == modified.projectSettings)
}

@Test(.enabled(if: executable != nil, "Needs a local service."))
@MainActor func projectEditorKeepsSMTPOnThisMac() async throws {
    let key = UUID().uuidString
    let directory = URL.temporaryDirectory.appending(path: key, directoryHint: .isDirectory)
    let defaults = try #require(UserDefaults(suiteName: key))
    defer {
        defaults.removePersistentDomain(forName: key)
        try? FileManager.default.removeItem(at: directory)
    }
    let (listener, local) = try launch("serve", directory: directory.appending(path: "local"))
    defer { listener.terminate(); listener.waitUntilExit() }
    let (relay, owner) = try launch("relay", directory: directory.appending(path: "relay"))
    defer { relay.terminate(); relay.waitUntilExit() }
    let unpaired = try Client(server: owner.base.absoluteString)
    let request = try await unpaired.requestReader(name: "Test Mac")
    try await owner.approve(request)
    let token = try await unpaired.waitForApproval(request)
    let reader = try Client(server: owner.base.absoluteString, token: token)
    let mailbox = Mailbox(local: local, relay: reader, defaults: defaults)
    await mailbox.refresh()
    let draft = ProjectDraft(mailbox: mailbox, project: "", suggestedDomain: "example.test")
    try #require(draft.canAddPort)
    draft.name = "Receipts"
    draft.preferences.pinned = true
    let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
    draft.options.logo = png
    draft.options.color = "#E2791B"
    draft.usesPort = true
    // Ask the OS for a spare loopback port. Release it before the listener binds.
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    try #require(fd >= 0)
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
        }
    }
    close(fd)
    try #require(bound)
    draft.port = String(UInt16(bigEndian: address.sin_port))
    try #require(await draft.save())
    let smtp = try #require(mailbox.nearby.status?.projectSMTP?["Receipts"])
    #expect(smtp == "127.0.0.1:\(draft.port)")
    #expect(mailbox.nearby.status?.projectSettings?["Receipts"]?.domains.isEmpty == true)
    #expect(mailbox.fleet.status?.projectSettings?["Receipts"]?.smtpPort == 0)
    #expect(mailbox.fleet.status?.projectSettings?["Receipts"]?.domains == ["example.test"])
    let saved = try await owner.status(includeProjects: true).projectSettings?["Receipts"]
    #expect(saved?.logo == png)
    #expect(saved?.color == "#E2791B")
    #expect(try await reader.projectAction(.list, name: "Receipts").isEmpty)
    #expect(mailbox.preferences(for: "Receipts").pinned)
    try send(to: smtp, in: directory, project: "")
    await mailbox.refresh()
    let capture = try #require(mailbox.messages.first)
    #expect(capture.project == "Receipts")
    let pending = try await mailbox.projectAction(.preview, name: capture.project)
    #expect(mailbox.localOnlyCount(in: capture.project, excluding: pending, clearing: true) == 1)
    do {
        try await mailbox.projectAction(.save, name: capture.project, ids: [capture.id])
        Issue.record("A local capture cannot be saved on the relay until uploaded")
    } catch let error as ClientError {
        #expect(error.localizedDescription.contains("only on this Mac"))
    }
    let stale = ProjectDraft(mailbox: mailbox, project: "Receipts", suggestedDomain: nil)
    stale.usesPort = false
    _ = try await owner.editProject(name: "Receipts", senders: ["new@example.test"], previous: [])
    #expect(await stale.save() == false)
    #expect(try await local.status(includeProjects: true).projectSMTP?["Receipts"] == smtp)
    #expect(mailbox.projectRules?["Receipts"] == ["new@example.test"])
}
#endif

#if os(macOS)
@Test(.enabled(if: executable != nil, "Needs a local service."))
@MainActor func assignMailAndUndoAcrossReaders() async throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: directory) }
    let (listener, owner) = try launch("serve", directory: directory)
    defer { listener.terminate(); listener.waitUntilExit() }
    let unpaired = try Client(server: owner.base.absoluteString)
    let pairing = try await unpaired.requestReader(name: "Laptop")
    try await owner.approve(pairing)
    let reader = try await Client(server: owner.base.absoluteString, token: unpaired.waitForApproval(pairing))
    let status = try await owner.status()
    let smtp = try #require(status.smtp)
    _ = try await owner.editProject(name: "Billing", senders: [], previous: nil)
    _ = try await owner.editProject(name: "Studio", senders: [], previous: nil)
    for _ in 0..<3 { try send(to: smtp, in: directory, project: "") }
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let mailbox = Mailbox(local: reader, defaults: defaults)
    let second = Mailbox(local: owner, defaults: defaults)
    await mailbox.refresh()
    let ids = Array(mailbox.messages.prefix(2).map(\.id))
    let draft = try await mailbox.previewAssignment(name: "Billing", ids: ids)
    let selection = try #require(draft.preview.choices?.first)
    #expect(selection.scope == .selected)
    #expect(!selection.allowsRule)
    #expect(draft.matches(selection).count == 2)
    let result = try await mailbox.applyAssignment(draft.applying(selection, future: true), client: reader)
    let undo = try #require(result)
    await second.refresh()
    await second.refresh()
    #expect(second.messages.filter { $0.project == "Billing" }.map(\.id) == ids)
    #expect(second.projectRules?["Billing"] == [])
    #expect(second.previewProject(name: "Studio", senders: ["studio@example.test"], options: ProjectOptions()) == 1)
    try await mailbox.applyAssignment(AssignmentRequest(undo: undo), client: reader)
    #expect(mailbox.messages.allSatisfy { $0.project == "Unsorted" })

    let current = try await mailbox.previewAssignment(name: "Studio", ids: ids)
    let sender = try #require(current.preview.choices?.first { $0.scope == .sender })
    #expect(sender.allowsRule)
    #expect(sender.ids.count == 3)
    let saved = try await mailbox.applyAssignment(current.applying(sender, future: true), client: reader)
    try send(to: smtp, in: directory, project: "")
    await second.refresh()
    #expect(second.messages.count == 4)
    #expect(second.messages.allSatisfy { $0.project == "Studio" })
    #expect(second.projectRules?["Studio"] == ["studio@example.test"])
    let ruleUndo = try #require(saved)
    try await mailbox.applyAssignment(AssignmentRequest(undo: ruleUndo), client: reader)
    #expect(mailbox.messages.allSatisfy { $0.project == "Unsorted" })

    let commands = ProjectCommands()
    func settle() async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while commands.busy && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!commands.busy)
        #expect(commands.error == nil)
    }
    commands.prepareAssignment("Billing", ids: Set(ids), quick: true, mailbox: mailbox)
    try await settle()
    #expect(commands.assignment?.preview.choices?.count == 4)
    #expect(commands.receipt == nil)
    commands.prepareAssignment("Billing", ids: [ids[0]], quick: true, mailbox: mailbox)
    try await settle()
    #expect(commands.assignment == nil)
    let receipt = try #require(commands.receipt)
    #expect(!receipt.future)
    #expect(mailbox.messages.filter { $0.project == "Billing" }.map(\.id) == [ids[0]])
    commands.undoAssignment(receipt, mailbox: mailbox)
    try await settle()
    #expect(commands.receipt == nil)
    #expect(mailbox.messages.allSatisfy { $0.project == "Unsorted" })
}
#endif
