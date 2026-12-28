#if os(macOS) && DEBUG
import SwiftUI

/// Test-only. Connects to throwaway services and opens a named state, so a
/// capture can be compared with the mock-up. Release builds don't contain it.
@MainActor
enum MacScenes {
    typealias Scene = @MainActor (MacModel, Mailbox) async -> Void
    /// Each feature file adds its own with `static let inboxScenes: [String: Scene]`.
    static var all: [String: Scene] { inboxScenes.merging(readerScenes) { $1 }.merging(fleetScenes) { $1 }.merging(agentScenes) { $1 } }

    static let clients: (local: Client?, relay: Client?)? = {
        let env = ProcessInfo.processInfo.environment
        guard let root = env["MAILCATCHER_SCENE_DATA"] else { return nil }
        func client(_ name: String) -> Client? {
            guard let text = try? String(contentsOfFile: root + "/" + name + ".client", encoding: .utf8) else { return nil }
            let parts = text.split(whereSeparator: \.isWhitespace).map(String.init)
            return parts.count == 2 ? try? Client(server: parts[0], token: parts[1]) : nil
        }
        return (client("local"), client("relay"))
    }()

    /// Runs `MAILCATCHER_SCENE`, then says so on standard output.
    static func run(_ model: MacModel, _ mailbox: Mailbox) async {
        let env = ProcessInfo.processInfo.environment
        guard let name = env["MAILCATCHER_SCENE"] else { return }
        if env["MAILCATCHER_SCENE_DARK"] != nil { NSApp.appearance = NSAppearance(named: .darkAqua) }
        for _ in 0..<50 where mailbox.messages.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
        if let size = env["MAILCATCHER_SCENE_SIZE"]?.split(separator: "x").compactMap({ Double($0) }), size.count == 2,
           let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" || $0.title == "Mailcatcher" }) {
            window.setContentSize(NSSize(width: size[0], height: size[1]))
        }
        guard let scene = all[name] else { print("SCENE missing", name); return }
        await scene(model, mailbox)
        try? await Task.sleep(for: .milliseconds(900))
        print("SCENE ready"); fflush(stdout)
    }

    /// The newest message whose subject contains these words.
    static func find(_ words: String, _ mailbox: Mailbox) -> Message? { mailbox.messages.first { $0.subject.localizedStandardContains(words) } }
}
#endif
