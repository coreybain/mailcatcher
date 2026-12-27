#if os(macOS)
import Foundation
import Testing
@testable import MailcatcherCore

@MainActor
struct MacUpdateTests {
    private let suite = "MacUpdateTests.\(UUID().uuidString)"
    private var preferences: UserDefaults { UserDefaults(suiteName: suite)! }
    private var installed: UpdateReport { UpdateReport(current: "1.0.0", configured: true) }
    private var staged: UpdateReport { UpdateReport(current: "1.0.0", configured: true, ready: "1.1.0") }

    @Test func notesFollowTheVerifiedDownloadAcrossFailedAndSuccessfulChecks() async throws {
        defer { preferences.removePersistentDomain(forName: suite) }
        let data = Data("""
        {"current":"1.0.0","configured":true,"ready":"1.1.0","repository":"Example/Updates",
         "installedHighlights":[{"title":"Inbox","detail":"Scan compact rows."}],
         "highlights":[{"title":"Mail alerts","detail":"Open a message.","symbol":"bell"}]}
        """.utf8)
        let cached = try JSONDecoder().decode(UpdateReport.self, from: data)
        var next = UpdateReport(current: "1.0.0", configured: true, ready: "1.2.0", error: "Offline")
        var commands = [UpdateCommand]()
        let updates = MacUpdates(preferences: preferences) { command in
            commands.append(command)
            return command == .status ? cached : next
        } quit: { Issue.record("The user did not select this release") }

        await updates.start()
        #expect(updates.issue == "Offline")
        #expect(updates.installed?.notesURL?.lastPathComponent == "v1.0.0")
        #expect(updates.installed?.highlights.map(\.title) == ["Inbox"])
        #expect(updates.ready?.notesURL?.absoluteString == "https://github.com/Example/Updates/releases/tag/v1.1.0")
        #expect(updates.ready?.highlights == [UpdateHighlight(title: "Mail alerts", detail: "Open a message.", symbol: "bell")])

        next = UpdateReport(current: "1.0.0", configured: true, ready: "1.2.0", repository: "Example/Updates")
        await updates.check()
        #expect(updates.ready?.highlights.isEmpty == true)
        #expect(updates.ready?.notesURL?.lastPathComponent == "v1.2.0")
        await updates.install(version: "1.1.0")
        #expect(commands == [.status, .prepare, .status, .prepare])

        next = installed
        await updates.check()
        #expect(updates.ready == nil)
    }

    @Test func launchStagesWithoutRestartAndOnlyInstallsTheVerifiedVersion() async {
        defer { preferences.removePersistentDomain(forName: suite) }
        var commands = [UpdateCommand]()
        var quits = 0
        let updates = MacUpdates(preferences: preferences) { command in
            commands.append(command)
            return command == .prepare ? staged : installed
        } quit: { quits += 1 }

        await updates.install(version: "1.1.0")
        await updates.start()
        #expect(commands == [.status, .prepare])
        #expect(updates.current == "1.0.0")
        #expect(updates.ready?.version == "1.1.0")
        #expect(updates.lastCheck != nil)
        #expect(quits == 0)
        await updates.install(version: "1.1.0")
        await updates.install(version: "1.1.0")
        await updates.check()
        #expect(commands == [.status, .prepare, .install("1.1.0")])
        #expect(quits == 1)
    }

    @Test func optOutPersistsAndStillChecksTheLocalCache() async {
        defer { preferences.removePersistentDomain(forName: suite) }
        MacUpdates(preferences: preferences).automatic = false
        var commands = [UpdateCommand]()
        let updates = MacUpdates(preferences: preferences) { command in
            commands.append(command)
            return command == .status ? staged : installed
        } quit: { Issue.record("A check cannot restart the app") }
        await updates.start()
        #expect(!updates.automatic)
        #expect(commands == [.status])
        #expect(updates.ready?.version == "1.1.0")
        #expect(updates.lastCheck == nil)
        await updates.check()
        #expect(commands == [.status, .prepare])
        #expect(updates.ready == nil)
        #expect(updates.checkedThisSession)
    }

    @Test func developmentBuildsSkipNetworkAndIgnoreCachedVersions() async {
        defer { preferences.removePersistentDomain(forName: suite) }
        var commands = [UpdateCommand]()
        let updates = MacUpdates(preferences: preferences) { command in
            commands.append(command)
            return UpdateReport(current: "dev", configured: false, ready: "1.1.0")
        } quit: { Issue.record("A development build cannot install updates") }
        await updates.monitor()
        await updates.check()
        await updates.install(version: "1.1.0")
        #expect(commands == [.status])
        #expect(!updates.configured)
        #expect(updates.installed == nil)
        #expect(updates.ready == nil)
        #expect(updates.phase == .idle)
    }

    @Test func automaticChecksRespectTheSixHourScheduleAndOptOut() async {
        defer { preferences.removePersistentDomain(forName: suite) }
        var commands = [UpdateCommand]()
        let updates = MacUpdates(preferences: preferences) { command in
            commands.append(command)
            return installed
        } quit: { Issue.record("No restart requested") }
        var interval = 0
        await updates.monitor { duration in
            #expect(duration == .seconds(6 * 60 * 60))
            interval += 1
            if interval == 2 { updates.automatic = false }
            if interval == 3 { throw CancellationError() }
        }
        #expect(commands == [.status, .prepare, .prepare])
    }

    @Test func failedDownloadOnlyOffersAnIndependentlyVerifiedCache() async {
        defer { preferences.removePersistentDomain(forName: suite) }
        var cache = staged
        var commands = [UpdateCommand]()
        let updates = MacUpdates(preferences: preferences) { command in
            commands.append(command)
            if command == .status { return cache }
            return UpdateReport(current: "1.0.0", configured: true, ready: "2.0.0", error: "Offline")
        } quit: { Issue.record("No restart requested") }
        await updates.start()
        #expect(commands == [.status, .prepare, .status])
        #expect(updates.ready?.version == "1.1.0")
        #expect(updates.issue == "Offline")
        #expect(updates.lastCheck == nil)
        cache = installed
        await updates.check()
        #expect(updates.ready == nil)
    }

    @Test(arguments: [true, false])
    func failedOrMalformedInstallKeepsAppRunning(throwsError: Bool) async {
        defer { preferences.removePersistentDomain(forName: suite) }
        let updates = MacUpdates(preferences: preferences) { command in
            if case .install = command {
                if throwsError { throw CocoaError(.fileReadCorruptFile) }
                return UpdateReport(current: "1.0.0", configured: true, error: "Verification failed")
            }
            return staged
        } quit: { Issue.record("Install failed") }
        await updates.start()
        await updates.install(version: "1.1.0")
        #expect(updates.ready == nil)
        #expect(updates.issue != nil)
        #expect(updates.installFailed)
        #expect(updates.phase == .idle)
        await updates.check()
        #expect(!updates.installFailed)
        #expect(updates.issue == nil)
        #expect(updates.ready?.version == "1.1.0")
    }

    @Test func repeatedChecksAndRestartsCannotRaceADownload() async {
        defer { preferences.removePersistentDomain(forName: suite) }
        var commands = [UpdateCommand]()
        var continuation: CheckedContinuation<Void, Never>?
        let updates = MacUpdates(preferences: preferences) { command in
            commands.append(command)
            if command == .prepare {
                await withCheckedContinuation { continuation = $0 }
            }
            return staged
        } quit: { Issue.record("A download is still in progress") }
        let launch = Task { await updates.start() }
        while continuation == nil { await Task.yield() }
        await updates.check()
        await updates.install(version: "1.1.0")
        #expect(updates.phase == .checking)
        #expect(commands == [.status, .prepare])
        continuation?.resume()
        await launch.value
        #expect(updates.phase == .idle)
    }

    @Test func installReplyArrivesBeforeTheHelperExits() async throws {
        let executable = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let timeout = executable.appendingPathExtension("timeout")
        defer {
            try? FileManager.default.removeItem(at: executable)
            try? FileManager.default.removeItem(at: timeout)
        }
        // Model an installer that closes stdout, then waits for the app.
        let script = """
        #!/bin/sh
        test "$*" = "app-update install --version 1.1.0" || exit 2
        echo '{"current":"1.0.0","configured":true}'
        exec 1>&-
        i=0
        while test -e "$0"; do
            i=$((i+1))
            if test "$i" -gt 100; then touch "$0.timeout"; exit 1; fi
            sleep 0.03
        done
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let report = try await UpdateHelper(executable: executable).run(.install("1.1.0"))
        #expect(report.configured)
        #expect(report.error == nil)
        #expect(!FileManager.default.fileExists(atPath: timeout.path))
    }
}
#endif
