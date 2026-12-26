#if os(macOS)
import Foundation

enum LivePollError: Error {
    case invalidCursor, alreadyPolling
}

struct LiveEvents: Decodable, Sendable {
    let cursor: String
    let messageIds: [String]
}

// Event IDs are hints to reread the authoritative inbox. Never turn them
// directly into alerts or make a request to a destination from an event.
struct LivePollState {
    private(set) var cursor: String?
    private var failures = 0
    private var fastEmpty = 0

    struct Step {
        let refresh: Bool
        let delay: Duration
        let live: Bool
    }

    mutating func receive(_ page: LiveEvents, elapsed: Duration) -> Step {
        let wake = (cursor != page.cursor || page.cursor.isEmpty) && !page.messageIds.isEmpty
        cursor = page.cursor.isEmpty ? nil : page.cursor
        failures = 0
        if !wake && elapsed < .seconds(2) {
            fastEmpty = min(fastEmpty + 1, 4)
            return Step(refresh: false, delay: .seconds(1 << fastEmpty), live: false)
        }
        fastEmpty = 0
        // Bound repeated instantaneous nonempty responses too.
        return Step(refresh: wake, delay: max(.zero, .milliseconds(500) - elapsed), live: true)
    }

    mutating func retry(after error: any Error) -> Duration {
        failures = min(failures + 1, 5)
        if error is PushUnavailable { return .seconds(300) }
        if let error = error as? LivePollError {
            switch error {
            case .invalidCursor: cursor = nil
            case .alreadyPolling: return .seconds(4)
            }
        }
        return .seconds(min(60, 2 << failures))
    }
}

// This connection has no operation for uploading mail. Only an explicitly
// paired listener can publish captures to the relay.
protocol LiveRelay: Sendable {
    func registerLive(id: UUID) async throws
    func events(id: UUID, after: String?) async throws -> LiveEvents
    func removePush(id: UUID) async throws
}

extension Client: LiveRelay {}

@MainActor
final class LiveSubscription {
    private let id: UUID
    private let relay: any LiveRelay
    private let worker: Task<Void, Never>

    init(id: UUID, relay: any LiveRelay, status: @escaping @MainActor (Bool) -> Void,
         wake: @escaping @MainActor () async -> Void) {
        self.id = id
        self.relay = relay
        self.worker = Task {
            var state = LivePollState()
            var registered = false
            while !Task.isCancelled {
                do {
                    if !registered {
                        // Finish a pending PUT before removing the registration.
                        let registration = Task { try await relay.registerLive(id: id) }
                        try await registration.value
                        try Task.checkCancellation()
                        registered = true
                    }
                    let start = ContinuousClock.now
                    let page = try await relay.events(id: id, after: state.cursor)
                    try Task.checkCancellation()
                    let step = state.receive(page, elapsed: start.duration(to: .now))
                    status(step.live)
                    if step.refresh { await wake() }
                    if step.delay > .zero { try await Task.sleep(for: step.delay) }
                } catch {
                    guard !Task.isCancelled else { return }
                    status(false)
                    if !(error is LivePollError) { registered = false }
                    do { try await Task.sleep(for: state.retry(after: error)) }
                    catch { return }
                }
            }
        }
    }

    deinit { worker.cancel() }

    func cancel() { worker.cancel() }

    func remove() async throws {
        cancel()
        await worker.value
        try await relay.removePush(id: id)
    }
}
#endif
