import Foundation
import Security

// Only a reader's credentials are stored here. The bundled listener owns its own
// private token file so an external system service never needs our credentials.
enum ReaderKeychain: String {
    case relay = "paired-reader"
    case local = "local-reader"

    private var lookup: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.spiritdevs.Mailcatcher",
            kSecAttrAccount as String: rawValue + (ProcessInfo.processInfo.environment["MAILCATCHER_DATA_DIR"] ?? "")
        ]
    }

    func load() throws -> Client? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup.merging([kSecReturnData as String: true]) { _, new in new } as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let record = try? JSONDecoder().decode([String: String].self, from: data),
              let address = record["server"], let token = record["token"], !token.isEmpty else {
            throw ClientError("Unlock the device to read your connection credentials.")
        }
        return try Client(server: address, token: token)
    }

    func save(_ client: Client) throws {
        let data = try JSONEncoder().encode(["server": client.base.absoluteString, "token": client.token])
        let values: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let status = SecItemUpdate(lookup as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            let item = lookup.merging(values) { _, new in new }
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
                throw ClientError("Couldn’t save this connection in Keychain.")
            }
        } else if status != errSecSuccess {
            throw ClientError("Couldn’t update this connection in Keychain.")
        }
    }

    func remove() throws {
        let status = SecItemDelete(lookup as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ClientError("Couldn’t remove the connection from Keychain.")
        }
    }
}

#if os(macOS)
@MainActor
final class Listener {
    static let address = "http://127.0.0.1:1080"
    static var directory: URL {
        if let path = ProcessInfo.processInfo.environment["MAILCATCHER_DATA_DIR"], path.hasPrefix("/") {
            return URL(filePath: path, directoryHint: .isDirectory)
        }
        return URL.applicationSupportDirectory.appending(path: "Mailcatcher/Listener", directoryHint: .isDirectory)
    }
    private var child: Process?
    var exited: Bool { child?.isRunning == false }

    static var computerName: String { Host.current().localizedName ?? ProcessInfo.processInfo.hostName }

    func start() async throws -> Client {
        let root = Self.directory
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let tokenFile = root.appending(path: "owner.token")

        func owner() throws -> Client {
            let token = try String(contentsOf: tokenFile, encoding: .utf8)
            let client = try Client(server: Self.address, token: token)
            guard !client.token.isEmpty else { throw ClientError("The listener is starting.") }
            return client
        }
        if let existing = try? owner(), let status = try? await existing.status(), status.mode == "listener" {
            return existing
        }
        // A boot service owns its own inbox. Never start a competing helper.
        do {
            _ = try await Client(server: Self.address).status()
            throw ClientError("Another service is using port 1080.")
        } catch is AccessDenied {
            throw ClientError("A listener is already running. Pair with the system listener to use it.")
        } catch let error as URLError where error.code == .cannotConnectToHost {
            // The bundled listener can claim the port.
        }
        try Task.checkCancellation()
        let helper = Bundle.main.bundleURL.appending(path: "Contents/Helpers/mcatch")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw ClientError("This build doesn’t include the listener. Build mcatch and rebuild the Mac app.")
        }
        if child?.isRunning != true {
            let process = Process()
            process.executableURL = helper
            process.arguments = ["serve", "--data-dir", root.path, "--http", "127.0.0.1:1080", "--smtp", "127.0.0.1:1025"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            child = process
        }
        for _ in 0..<24 {
            try await Task.sleep(for: .milliseconds(150))
            if let client = try? owner(), let status = try? await client.status(), status.mode == "listener" { return client }
            if child?.isRunning != true { break }
        }
        throw ClientError("Couldn’t start the local listener. Check whether ports 1025 and 1080 are free.")
    }

    func stop() {
        if let child, child.isRunning { child.terminate() }
        child = nil
    }
}
#endif
