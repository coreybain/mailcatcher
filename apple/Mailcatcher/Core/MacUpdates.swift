#if os(macOS)
import AppKit
import Observation

enum UpdateCommand: Equatable, Sendable {
    case status, prepare, install(String)

    var arguments: [String] {
        switch self {
        case .status: ["app-update", "status"]
        case .prepare: ["app-update", "prepare"]
        case .install(let version): ["app-update", "install", "--version", version]
        }
    }
}

struct UpdateReport: Decodable, Sendable {
    let current: String
    let configured: Bool
    var ready: String?
    var repository: String?
    var highlights: [UpdateHighlight]?
    var installedHighlights: [UpdateHighlight]?
    var error: String?
}

struct UpdateHighlight: Decodable, Sendable, Equatable {
    let title: String
    let detail: String
    var symbol: String?
}

struct ReleaseNotes: Sendable, Equatable {
    let version: String
    let highlights: [UpdateHighlight]
    let notesURL: URL?

    init(version: String, highlights: [UpdateHighlight]?, repository: String?) {
        self.version = version
        self.highlights = Array((highlights ?? []).prefix(3))
        // The helper supplies the pinned repository. Never follow a link
        // from release prose, or link a cached download to /latest.
        notesURL = repository.flatMap { repository in
            URL(string: "https://github.com")?.appending(path: "\(repository)/releases/tag/v\(version)")
        }
    }
}

struct UpdateHelper: Sendable {
    var executable = Bundle.main.bundleURL.appending(path: "Contents/Helpers/mcatch")

    func run(_ command: UpdateCommand) async throws -> UpdateReport {
        // FileHandle.readToEnd blocks until the helper closes stdout. Keep it
        // off both the main actor and Swift's cooperative executor.
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result {
                    let process = Process()
                    let output = Pipe()
                    process.executableURL = executable
                    process.arguments = command.arguments
                    process.standardOutput = output
                    process.standardInput = FileHandle.nullDevice
                    process.standardError = FileHandle.nullDevice
                    try process.run()
                    // A successful installer waits for this app to quit before
                    // it relaunches Mailcatcher. Waiting for process exit here
                    // would deadlock the restart.
                    let data = try output.fileHandleForReading.readToEnd() ?? Data()
                    return try JSONDecoder().decode(UpdateReport.self, from: data)
                })
            }
        }
    }
}

@MainActor @Observable
final class MacUpdates {
    enum Phase { case loading, idle, checking, installing }

    private let preferences: UserDefaults
    private let perform: (UpdateCommand) async throws -> UpdateReport
    private let quit: () -> Void
    private static let automaticKey = "automaticallyDownloadMacUpdates"
    private static let lastCheckKey = "lastMacUpdateCheck"
    private(set) var current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
    private(set) var configured = false
    private(set) var phase: Phase = .loading
    private(set) var ready: ReleaseNotes?
    private(set) var installed: ReleaseNotes?
    private(set) var lastCheck: Date?
    private(set) var checkedThisSession = false
    private(set) var issue: String?
    private(set) var installFailed = false
    var automatic: Bool {
        didSet { preferences.set(automatic, forKey: Self.automaticKey) }
    }

    init(preferences: UserDefaults = .standard,
         perform: @escaping (UpdateCommand) async throws -> UpdateReport = { try await UpdateHelper().run($0) },
         quit: @escaping () -> Void = { NSApp.terminate(nil) }) {
        self.preferences = preferences
        self.perform = perform
        self.quit = quit
        automatic = preferences.object(forKey: Self.automaticKey) as? Bool ?? true
        lastCheck = preferences.object(forKey: Self.lastCheckKey) as? Date
    }

    func monitor(wait: (Duration) async throws -> Void = {
        try await Task.sleep(for: $0, tolerance: .seconds(60))
    }) async {
        await start()
        while configured && !Task.isCancelled {
            do { try await wait(.seconds(6 * 60 * 60)) }
            catch { return }
            if automatic { await check() }
        }
    }

    func start() async {
        guard phase == .loading else { return }
        // The local status command also verifies a previous download when
        // automatic checks are off. Never persist a "ready" flag ourselves.
        await readStatus()
        phase = .idle
        if automatic && !Task.isCancelled { await check() }
    }

    private func readStatus() async {
        do {
            let result = try await perform(.status)
            accept(result)
            issue = result.error
        } catch {
            // A developer build can be missing its helper entirely.
            ready = nil
        }
    }

    private func accept(_ report: UpdateReport) {
        if !report.current.isEmpty { current = report.current }
        configured = report.configured
        installed = configured ? ReleaseNotes(version: current, highlights: report.installedHighlights,
                                              repository: report.repository) : nil
        if configured, report.error == nil, let version = report.ready, !version.isEmpty, version != current {
            ready = ReleaseNotes(version: version, highlights: report.highlights, repository: report.repository)
        } else {
            ready = nil
        }
    }

    func check() async {
        guard phase == .idle, configured else { return }
        phase = .checking
        installFailed = false
        issue = nil
        defer { phase = .idle }
        let result = try? await perform(.prepare)
        guard let result, result.error == nil else {
            // A failed download can leave an older, valid release on disk.
            // Verify it again before offering the restart action.
            await readStatus()
            issue = result?.error ?? "Couldn’t check for updates. Try again."
            return
        }
        accept(result)
        if configured {
            checkedThisSession = true
            lastCheck = .now
            preferences.set(lastCheck, forKey: Self.lastCheckKey)
        }
    }

    func install(version: String) async {
        guard phase == .idle, configured, ready?.version == version else { return }
        phase = .installing
        issue = nil
        let result = try? await perform(.install(version))
        guard let result, result.configured, result.error == nil else {
            ready = nil
            issue = result?.error ?? "Couldn’t install the update. Check for updates and try again."
            installFailed = true
            phase = .idle
            return
        }
        quit()
    }
}
#endif
