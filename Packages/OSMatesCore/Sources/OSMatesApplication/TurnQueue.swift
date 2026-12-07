import Synchronization

// Callers one at a time, in the order they came, each in its own isolation: a free turn is taken without a suspension,
// so an actor's check and the turn it then takes hold together. A caller cancelled while it waits keeps its place.
public final class TurnQueue: Sendable {
    private let state = Mutex<(isHeld: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))

    public init() {}

    public var isHeld: Bool {
        state.withLock { $0.isHeld }
    }

    public var waiting: Int {
        state.withLock { $0.waiting.count }
    }

    public func takeIfFree() -> Bool {
        state.withLock { state in
            guard !state.isHeld else { return false }
            state.isHeld = true
            return true
        }
    }

    public nonisolated(nonsending) func take() async {
        if takeIfFree() {
            return
        }
        await withCheckedContinuation { continuation in
            let taken = state.withLock { state in
                guard state.isHeld else {
                    state.isHeld = true
                    return true
                }
                state.waiting.append(continuation)
                return false
            }
            if taken {
                continuation.resume()
            }
        }
    }

    public func pass() {
        let next = state.withLock { state -> CheckedContinuation<Void, Never>? in
            guard !state.waiting.isEmpty else {
                state.isHeld = false
                return nil
            }
            return state.waiting.removeFirst()
        }
        next?.resume()
    }

    public nonisolated(nonsending) func run<Result>(_ body: () async throws -> Result) async rethrows -> Result {
        await take()
        defer { pass() }
        return try await body()
    }
}

// A TurnQueue for each key: callers of one key one at a time, of different keys at once.
public final class KeyedTurnQueue<Key: Hashable & Sendable>: Sendable {
    // A key is here while its turn is held, with the callers that wait for it.
    private let turns = Mutex<[Key: [CheckedContinuation<Void, Never>]]>([:])

    public init() {}

    public func waiting(_ key: Key) -> Int {
        turns.withLock { $0[key]?.count ?? 0 }
    }

    private func takeIfFree(_ key: Key) -> Bool {
        turns.withLock { turns in
            guard turns[key] == nil else { return false }
            turns[key] = []
            return true
        }
    }

    public nonisolated(nonsending) func take(_ key: Key) async {
        if takeIfFree(key) {
            return
        }
        await withCheckedContinuation { continuation in
            let taken = turns.withLock { turns in
                guard turns[key] != nil else {
                    turns[key] = []
                    return true
                }
                turns[key, default: []].append(continuation)
                return false
            }
            if taken {
                continuation.resume()
            }
        }
    }

    public func pass(_ key: Key) {
        let next = turns.withLock { turns -> CheckedContinuation<Void, Never>? in
            guard let next = turns[key]?.first else {
                turns[key] = nil
                return nil
            }
            turns[key]?.removeFirst()
            return next
        }
        next?.resume()
    }
}
