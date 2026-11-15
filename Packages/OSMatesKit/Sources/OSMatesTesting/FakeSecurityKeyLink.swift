import Foundation
import OSMatesApplication
import Synchronization

// The CTAPHID side of the engine's security key: it keeps the reports the guest wrote and sends what the test gives.
public final class FakeSecurityKeyLink: SecurityKeyLink, Sendable {
    // In a struct: a Debug build re-wraps a closure in a Mutex's tuple at each withLock.
    private let state = Mutex(State())

    private struct State {
        var received: [Data] = []
        var send: (@Sendable (Data) -> Void)?
        var resets = 0
        var stopped = false
    }

    public init() {}

    public var received: [Data] { state.withLock { $0.received } }
    public var resets: Int { state.withLock { $0.resets } }
    public var isStopped: Bool { state.withLock { $0.stopped } }

    // A report for the guest, as the key sends one.
    public func reply(_ report: Data) {
        state.withLock { $0.send }?(report)
    }

    public func connect(send: @escaping @Sendable (Data) -> Void) {
        state.withLock { $0.send = send }
    }

    public func receive(_ report: Data) {
        state.withLock { $0.received.append(report) }
    }

    public func reset() {
        state.withLock { $0.resets += 1 }
    }

    public func stop() {
        state.withLock { $0.stopped = true }
    }
}
