import Foundation
import Synchronization
import Testing

@testable import OSMatesHypervisor

@Suite(.timeLimit(.minutes(1))) struct BlockIOThreadsTests {
    // A job that holds its thread until the gate opens, as one blocked in the kernel does.
    final class Gate: Sendable {
        private let condition = NSCondition()
        private let state = Mutex((waiting: 0, isOpen: false))

        func pass() {
            condition.withLock {
                state.withLock { $0.waiting += 1 }
                condition.broadcast()
                while !state.withLock({ $0.isOpen }) {
                    condition.wait()
                }
            }
        }

        func waitFor(_ count: Int) -> Bool {
            let deadline = Date.now.addingTimeInterval(5)
            return condition.withLock {
                while state.withLock({ $0.waiting }) < count {
                    guard condition.wait(until: deadline) else { return false }
                }
                return true
            }
        }

        func open() {
            condition.withLock {
                state.withLock { $0.isOpen = true }
                condition.broadcast()
            }
        }
    }

    @Test func givesEachThreadABufferOfItsOwn() {
        let pool = BlockIOThreads(name: "test", count: 32, bufferSize: 128 << 10)
        let gate = Gate()
        let buffers = Mutex<[(address: Int, count: Int)]>([])
        for _ in 0..<32 {
            pool.submit { buffer in
                buffers.withLock { $0.append((Int(bitPattern: buffer.baseAddress), buffer.count)) }
                gate.pass()
            }
        }
        #expect(gate.waitFor(32), "every job holds a thread at once")
        gate.open()
        pool.drain()
        let seen = buffers.withLock { $0 }
        #expect(Set(seen.map(\.address)).count == 32)
        #expect(seen.allSatisfy { $0.count == 128 << 10 && $0.address % BlockIOThreads.bufferAlignment == 0 })

        let later = Mutex(0)
        pool.submit { buffer in later.withLock { $0 = Int(bitPattern: buffer.baseAddress) } }
        pool.stop()
        #expect(seen.map(\.address).contains(later.withLock { $0 }), "a later job takes the buffer of its thread")
    }

    // A disk job runs at the QoS of the vCPUs that wait for it, whatever thread submitted it (ADR-0070).
    @Test func runsDiskWorkAtUserInitiatedQoS() {
        let pool = BlockIOThreads(name: "test", count: 2, bufferSize: 4096)
        let seen = Mutex<DispatchQoS.QoSClass?>(nil)
        pool.submit { _ in seen.withLock { $0 = DispatchQoS.QoSClass(rawValue: qos_class_self()) } }
        pool.stop()
        #expect(seen.withLock { $0 } == .userInitiated)
    }
}
