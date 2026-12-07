import Foundation
import OSMatesGPU
import Synchronization

// A host-visible region that answers when a test says, as the framework does later on the device's queue.
public final class FakeGPUSharedMemory: GPUSharedMemory, @unchecked Sendable {
    public struct Refused: Error, CustomStringConvertible {
        public var description: String { "the fake region refused" }
    }

    public enum Operation: Equatable, Sendable {
        case map(offset: UInt64, length: UInt64)
        case unmap(offset: UInt64, length: UInt64)
    }

    public struct State: Sendable {
        // Every operation asked, in order.
        public var operations: [Operation] = []
        // What the guest sees now: each mapped offset's host memory and length.
        public var mapped: [UInt64: (address: UInt, length: UInt64)] = [:]
        public var violations: [String] = []
        // Answers at once, inside the call.
        public var answersAtOnce = false
    }

    public let size: UInt64
    public let page: UInt64
    private let state = Mutex(State())
    private let waiting = Mutex<[(operation: Operation, address: UInt, done: @Sendable ((any Error)?) -> Void)]>([])

    public init(size: UInt64, page: UInt64 = 16384) {
        self.size = size
        self.page = page
    }

    public var current: State { state.withLock { $0 } }

    public func update(_ change: (inout State) -> Void) {
        state.withLock { change(&$0) }
    }

    public var waitingCount: Int { waiting.withLock { $0.count } }

    public func map(
        _ bytes: UnsafeMutableRawPointer, at offset: UInt64, length: UInt64,
        done: @escaping @Sendable ((any Error)?) -> Void
    ) {
        ask(.map(offset: offset, length: length), address: UInt(bitPattern: bytes), done: done)
    }

    public func unmap(at offset: UInt64, length: UInt64, done: @escaping @Sendable ((any Error)?) -> Void) {
        ask(.unmap(offset: offset, length: length), address: 0, done: done)
    }

    private func ask(_ operation: Operation, address: UInt, done: @escaping @Sendable ((any Error)?) -> Void) {
        let atOnce = state.withLock { state in
            state.operations.append(operation)
            return state.answersAtOnce
        }
        waiting.withLock { $0.append((operation, address, done)) }
        if atOnce {
            answer()
        }
    }

    // Answers the oldest `count` operations. A refused map changes nothing the guest sees; a refused unmap is of a
    // machine that is gone, which shows the guest nothing.
    public func answer(_ count: Int = .max, refusing: Bool = false) {
        let taken = waiting.withLock { list in
            let taken = Array(list.prefix(count))
            list.removeFirst(taken.count)
            return taken
        }
        for (operation, address, done) in taken {
            if case .unmap = operation {
                apply(operation, address: address)
            } else if !refusing {
                apply(operation, address: address)
            }
            done(refusing ? Refused() : nil)
        }
    }

    // Whether the guest sees any of `length` bytes from `bytes`.
    public func sees(_ bytes: UnsafeMutableRawPointer, length: Int) -> Bool {
        let start = UInt(bitPattern: bytes)
        let end = start + UInt(max(length, 1))
        return state.withLock { state in
            state.mapped.values.contains { $0.address < end && start < $0.address + UInt($0.length) }
        }
    }

    private func apply(_ operation: Operation, address: UInt) {
        state.withLock { state in
            switch operation {
            case .map(let offset, let length):
                if offset % page != 0 || length % page != 0 || address % 16384 != 0 || offset + length > size {
                    state.violations.append("a map off the region's pages or past the region: \(offset) + \(length)")
                }
                if state.mapped.contains(where: { $0.key < offset + length && offset < $0.key + $0.value.length }) {
                    state.violations.append("a map over a mapping at \(offset)")
                }
                state.mapped[offset] = (address, length)
            case .unmap(let offset, let length):
                if state.mapped[offset]?.length != length {
                    state.violations.append("an unmap of what was not mapped at \(offset) + \(length)")
                }
                state.mapped[offset] = nil
            }
        }
    }
}
