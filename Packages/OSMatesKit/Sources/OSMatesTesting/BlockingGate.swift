import Dispatch
import Foundation
import Synchronization

// A synchronous port's hold: it blocks the caller while held, at most `limit`, so a missing release fails the test.
final class BlockingGate: Sendable {
    static let limit = Duration.seconds(30)

    private let state = Mutex<(held: Bool, waiters: [ObjectIdentifier: DispatchSemaphore])>((false, [:]))

    var isHeld: Bool {
        get { state.withLock { $0.held } }
        set {
            if newValue {
                hold()
            } else {
                release()
            }
        }
    }

    func hold() {
        state.withLock { $0.held = true }
    }

    func release() {
        let waiters = state.withLock { state in
            state.held = false
            defer { state.waiters = [:] }
            return Array(state.waiters.values)
        }
        for waiter in waiters {
            waiter.signal()
        }
    }

    // True once released, or at once while open; false when `limit` passed first.
    func pass() -> Bool {
        let semaphore = DispatchSemaphore(value: 0)
        let id = ObjectIdentifier(semaphore)
        let waits = state.withLock { state in
            guard state.held else { return false }
            state.waiters[id] = semaphore
            return true
        }
        guard waits else { return true }
        let nanoseconds = Int(Self.limit / .nanoseconds(1))
        if semaphore.wait(timeout: .now() + .nanoseconds(nanoseconds)) == .success { return true }
        return state.withLock { $0.waiters.removeValue(forKey: id) } == nil
    }
}

// What a fake's call fails with when its test held it past BlockingGate.limit without releasing it.
struct HeldPastLimit: Error, CustomStringConvertible {
    let call: String

    var description: String {
        "\(call) was held for \(BlockingGate.limit) and never released"
    }
}
