import Foundation
import OSMatesApplication
import OSMatesDomain

// osmatesd as launchd leaves it when it cannot spawn it: no request is answered, even when cancelled, until `end()`.
public final class SilentDaemon: EditionSource, ManagedPolicySource {
    private struct State {
        var asked = 0
        var waiting: [CheckedContinuation<Void, Never>] = []
        var ended = false
    }

    private let state = Locked(State())

    public init() {}

    public var asked: Int {
        state.value.asked
    }

    public func reply<Reply>() async throws -> Reply {
        await withCheckedContinuation { continuation in
            let ended = state.withLock { state in
                state.asked += 1
                if !state.ended {
                    state.waiting.append(continuation)
                }
                return state.ended
            }
            if ended {
                continuation.resume()
            }
        }
        throw CancellationError()
    }

    public func end() {
        let waiting = state.withLock { state in
            defer {
                state.ended = true
                state.waiting = []
            }
            return state.waiting
        }
        for request in waiting {
            request.resume()
        }
    }

    public func entitlement() async throws -> Entitlement {
        try await reply()
    }

    public func managedPolicy() async throws -> ManagedPolicy {
        try await reply()
    }
}
