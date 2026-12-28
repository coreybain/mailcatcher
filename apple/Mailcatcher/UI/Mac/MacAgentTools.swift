#if os(macOS)
import AppKit

// Claude Code and Codex on this Mac. No command goes through a shell with
// anything interpolated: arguments are passed as a list, or read from files.

enum AgentTool: String, CaseIterable, Codable, Identifiable, Sendable {
    case claude, codex
    var id: String { rawValue }
    var title: String { self == .claude ? "Claude Code" : "Codex" }

    func adding(_ mcatch: String) -> [String] {
        ["mcp", "add"] + (self == .claude ? ["--scope", "user"] : []) + ["mailcatcher", "--", mcatch, "mcp"]
    }
    var removing: [String] { ["mcp", "remove"] + (self == .claude ? ["--scope", "user"] : []) + ["mailcatcher"] }

    /// The folders these tools install into. An app doesn't get the PATH from
    /// someone's shell, and running their shell to ask could run anything.
    static func folders(home: URL = .homeDirectory, path: String? = ProcessInfo.processInfo.environment["PATH"]) -> [URL] {
        var list = [".local/bin", ".claude/local", ".bun/bin", ".volta/bin", ".npm-global/bin", ".codex/bin"].map { home.appending(path: $0) }
        list += ["/opt/homebrew/bin", "/usr/local/bin"].map { URL(filePath: $0) }
        let node = home.appending(path: ".nvm/versions/node")
        list += ((try? FileManager.default.contentsOfDirectory(at: node, includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent.compare($1.lastPathComponent, options: .numeric) == .orderedDescending }.map { $0.appending(path: "bin") }
        list += (path ?? "").split(separator: ":").filter { $0.hasPrefix("/") }.map { URL(filePath: String($0)) }
        return list
    }

    func find(in folders: [URL] = AgentTool.folders()) -> URL? {
        folders.lazy.map { $0.appending(path: rawValue) }.first { file in
            let real = file.resolvingSymlinksInPath()
            guard FileManager.default.isExecutableFile(atPath: real.path),
                  let facts = try? FileManager.default.attributesOfItem(atPath: real.path), facts[.type] as? FileAttributeType == .typeRegular,
                  let mode = facts[.posixPermissions] as? Int, let owner = facts[.ownerAccountID] as? UInt32 else { return false }
            // Someone else's file, or one anybody can rewrite, is not the tool.
            return mode & 0o002 == 0 && (owner == 0 || owner == getuid())
        }
    }

    /// The command as a person would type it, to show before it runs.
    static func shown(_ words: [String]) -> String {
        words.map { word in
            word.range(of: #"^[A-Za-z0-9_@%+=:,./-]+$"#, options: .regularExpression) != nil ? word : "'" + word.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
        }.joined(separator: " ")
    }

    /// Runs the tool directly and gives back what it printed, up to 64 KB.
    @discardableResult
    func run(_ binary: URL, _ arguments: [String], wait: TimeInterval = 25) async throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = binary
        process.arguments = arguments
        process.currentDirectoryURL = .homeDirectory
        let own = ProcessInfo.processInfo.environment
        var environment = own.filter { ["HOME", "USER", "LOGNAME", "LANG", "TMPDIR", "SHELL"].contains($0.key) }
        // npm installs start with `env node`, which sits beside the tool.
        environment["PATH"] = [binary.deletingLastPathComponent().path, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"].joined(separator: ":")
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        return try await withCheckedThrowingContinuation { next in
            DispatchQueue.global(qos: .userInitiated).async {
                do { try process.run() } catch { return next.resume(throwing: AgentError.failed("Couldn’t start \(title).")) }
                let timer = DispatchSource.makeTimerSource(queue: .global())
                timer.schedule(deadline: .now() + wait)
                timer.setEventHandler { process.terminate() }
                timer.resume()
                var output = Data()
                while true {
                    let more = pipe.fileHandleForReading.availableData
                    if more.isEmpty { break }
                    if output.count < 64 << 10 { output.append(more) }
                }
                process.waitUntilExit()
                timer.cancel()
                let words = String(decoding: output.prefix(64 << 10), as: UTF8.self)
                if process.terminationReason == .uncaughtSignal { next.resume(throwing: AgentError.failed("\(title) didn’t answer in time.")) }
                else if process.terminationStatus != 0 { next.resume(throwing: AgentError.failed("\(title) said: " + FixMessage.line(words, 200))) }
                else { next.resume(returning: words) }
            }
        }
    }
}

/// The file `mcatch mcp` and `mcatch fix` read. Only this person can open it.
enum AgentFile {
    static var url: URL {
        if let path = ProcessInfo.processInfo.environment["MCATCH_FIX_CONFIG"], path.hasPrefix("/") { return URL(filePath: path) }
        return .applicationSupportDirectory.appending(path: "Mailcatcher/agent.json")
    }

    private struct Saved: Codable { let url: String; let token: String }

    static func read(_ file: URL = url) -> Client? {
        guard let data = try? Data(contentsOf: file), data.count <= 4096, let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return nil }
        return try? Client(server: saved.url, token: saved.token)
    }

    /// Writes beside the file and renames, so a reader never sees half of it
    /// and the token is never readable by anyone else, even for a moment.
    static func write(_ client: Client, to file: URL = url) throws {
        let folder = file.deletingLastPathComponent(), problem = AgentError.failed("Couldn’t save the agent connection.")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let draft = folder.appending(path: ".agent-" + UUID().uuidString)
        try Private.create(draft, JSONEncoder().encode(Saved(url: client.base.absoluteString, token: client.token)))
        guard rename(draft.path, file.path) == 0 else { unlink(draft.path); throw problem }
    }

    static func remove(_ file: URL = url) throws {
        guard unlink(file.path) == 0 || errno == ENOENT else { throw AgentError.failed("Couldn’t remove the agent connection.") }
    }
}

private enum Private {
    /// A new file that only this person can read. Fails if anything is there.
    static func create(_ file: URL, _ data: Data, mode: mode_t = 0o600) throws {
        let problem = AgentError.failed("Couldn’t write a private file.")
        let handle = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard handle >= 0 else { throw problem }
        let whole = data.withUnsafeBytes { bytes in
            var done = 0
            while done < bytes.count {
                let count = Darwin.write(handle, bytes.baseAddress! + done, bytes.count - done)
                if count <= 0 { return false }
                done += count
            }
            return fchmod(handle, mode) == 0 && fsync(handle) == 0
        }
        guard close(handle) == 0, whole else { unlink(file.path); throw problem }
    }
}

/// Opens an agent in Terminal with one long argument.
enum AgentTerminal {
    static let prefix = "mailcatcher-fix-"

    // The script never changes. What varies sits in three files beside it, and
    // zsh passes each one on as a single word. They are gone before it starts.
    static let script = """
    #!/bin/zsh -f
    # Written by Mailcatcher. It reads the three files beside it, removes them and itself, then starts your agent.
    here=${0:A:h}
    tool=$(<"$here/tool") && folder=$(<"$here/folder") && prompt=$(<"$here/prompt") || exit 1
    /bin/rm -f -- "$here/tool" "$here/folder" "$here/prompt" "$here/fix.command"
    /bin/rmdir -- "$here"
    cd -- "$folder" || exit 1
    clear
    exec "$tool" "$prompt"

    """

    static func prepare(_ tool: URL, in folder: URL, prompt: String, under parent: URL = .temporaryDirectory) throws -> URL {
        // An argument that starts with a dash would be read as an option.
        guard !prompt.hasPrefix("-"), !prompt.utf8.contains(0), prompt.utf8.count < 200_000 else { throw AgentError.failed("This request is too long to hand to Terminal.") }
        guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { throw AgentError.failed("That code folder is no longer there. Choose it again.") }
        sweep(parent)
        let place = parent.appending(path: prefix + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try Private.create(place.appending(path: "tool"), Data(tool.path.utf8))
            try Private.create(place.appending(path: "folder"), Data(folder.path.utf8))
            try Private.create(place.appending(path: "prompt"), Data(prompt.utf8))
            let command = place.appending(path: "fix.command")
            try Private.create(command, Data(script.utf8), mode: 0o700)
            return command
        } catch { discard(place); throw error }
    }

    @MainActor static func open(_ command: URL) async throws {
        let place = command.deletingLastPathComponent()
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else { discard(place); throw AgentError.failed("Couldn’t find Terminal.") }
        do { _ = try await NSWorkspace.shared.open([command], withApplicationAt: terminal, configuration: .init()) }
        catch { discard(place); throw AgentError.failed("Couldn’t open Terminal.") }
        // The script removes these itself. This covers a Terminal that never ran it.
        Task.detached { try? await Task.sleep(for: .seconds(60)); discard(place) }
    }

    static func discard(_ place: URL) {
        guard place.lastPathComponent.hasPrefix(prefix) else { return }
        try? FileManager.default.removeItem(at: place)
    }

    /// Clears anything an earlier crash left behind.
    private static func sweep(_ parent: URL) {
        let old = Date.now.addingTimeInterval(-600)
        for item in (try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.creationDateKey])) ?? []
        where item.lastPathComponent.hasPrefix(prefix) && ((try? item.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .now) < old { discard(item) }
    }
}
#endif
