import Foundation
import OSMatesDomain
import Synchronization

@testable import OSMatesRemote

// Two ends of a device connection in memory: what one sends the other's frames yield, and a close reaches both.
final class MemoryDeviceChannel: DeviceChannel, Sendable {
    let frames: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let state = Mutex<(peer: MemoryDeviceChannel?, closed: DeviceRefusal??, left: Bool, received: UInt16?)>(
        (nil, nil, false, nil))

    private init() {
        (frames, continuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
    }

    static func pair() -> (MemoryDeviceChannel, MemoryDeviceChannel) {
        let (left, right) = (MemoryDeviceChannel(), MemoryDeviceChannel())
        left.state.withLock { $0.peer = right }
        right.state.withLock { $0.peer = left }
        return (left, right)
    }

    // What this end closed with: nil while open, .some(nil) as done.
    var closedWith: DeviceRefusal?? { state.withLock { $0.closed } }

    // This end went with 1001, not done.
    var left: Bool { state.withLock { $0.left } }

    var endedNormally: Bool { state.withLock { $0.received == DeviceClose.normal } }

    func send(_ frame: Data) async {
        guard state.withLock({ $0.closed == nil && !$0.left }) else { return }
        state.withLock { $0.peer }?.continuation.yield(frame)
    }

    func send(binary frame: Data) async {
        await send(frame)
    }

    func waitUntilWritable() async {}

    func send(_ frame: Data, thenOnUnpairing last: Data) async {
        await send(frame)
    }

    func close(_ refusal: DeviceRefusal?, waiting: Duration) async {
        let peer = state.withLock { state -> MemoryDeviceChannel? in
            guard state.closed == nil, !state.left else { return nil }
            state.closed = .some(refusal)
            return state.peer
        }
        guard let peer else { return }
        // As a WebSocket's: this end reads on until the other answers with its close.
        peer.received(refusal == nil ? DeviceClose.normal : DeviceClose.refused)
        if state.withLock({ $0.received != nil }) {
            continuation.finish()
        }
    }

    // As a WebSocket's: the other end hears 1001, and this end doesn't wait for its answer.
    func leave() async {
        let peer = state.withLock { state -> MemoryDeviceChannel? in
            guard state.closed == nil, !state.left else { return nil }
            state.left = true
            return state.peer
        }
        peer?.received(DeviceClose.goingAway)
        continuation.finish()
    }

    // The connection was cut: neither end said it was done, and no close crosses it after.
    func cut() {
        let peer = state.withLock { state in
            defer { state.peer = nil }
            return state.peer
        }
        peer?.state.withLock { $0.peer = nil }
        continuation.finish()
        peer?.continuation.finish()
    }

    private func received(_ code: UInt16) {
        let answered = state.withLock { state in
            state.received = code
            return state.closed != nil
        }
        continuation.finish()
        if answered {
            state.withLock { $0.peer }?.continuation.finish()
        }
    }
}

struct TestFailure: Error, CustomStringConvertible {
    let description: String
}
