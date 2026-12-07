import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing
import vmnet

@testable import OSMatesVmnet

// Closures stand in for vmnet's calls, with short limits and intervals (ADR-0078), on a clock the test moves.
@Suite(.timeLimit(.minutes(1))) struct VmnetCallsTests {
    typealias Answer = @Sendable (Result<Int, VmnetError>) -> Void

    static let timing = VmnetCalls.Timing(
        probeAfter: .milliseconds(100), retryDelay: .milliseconds(10), unansweredLimit: 4)
    let clock = ManualClock()

    func calls() -> VmnetCalls {
        VmnetCalls(timing: Self.timing, clock: clock)
    }

    // A call whose body does not answer, once its limit passed on the clock.
    func pastItsLimit<Value: Sendable>(
        _ limit: Duration, _ call: @escaping @Sendable () async throws -> Value
    ) async throws -> Result<Value, any Error> {
        let calling = Task { try await call() }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: limit)
        return await calling.result
    }

    // A body that answers only when released, as a call vmnet never answers.
    final class Blocked: Sendable {
        private let answers = Mutex<[@Sendable () -> Void]>([])

        func body(_ value: Int) -> @Sendable (@escaping @Sendable (Result<Int, VmnetError>) -> Void) -> Void {
            { answer in self.answers.withLock { $0.append { answer(.success(value)) } } }
        }

        func release() {
            let waiting = answers.withLock { answers in
                defer { answers = [] }
                return answers
            }
            for answer in waiting {
                answer()
            }
        }
    }

    final class Count: Sendable {
        private let count = Mutex(0)

        func add() { count.withLock { $0 += 1 } }
        var value: Int { count.withLock { $0 } }
    }

    @Test func returnsTheBodysValueInTime() async throws {
        let calls = VmnetCalls(timing: Self.timing)
        let value = try await calls.call(.createNetwork, within: .seconds(1)) { (answer: @escaping Answer) in
            answer(.success(7))
        }
        #expect(value == 7)
    }

    @Test func aBodyPastItsLimitThrowsNoAnswer() async throws {
        let calls = calls()
        let blocked = Blocked()
        defer { blocked.release() }
        let calling = Task { try await calls.call(.createNetwork, within: .milliseconds(50), blocked.body(1)) }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: .milliseconds(49))
        #expect(clock.sleepers == 1, "not before its limit")
        clock.advance(by: .milliseconds(1))
        await #expect(throws: VmnetError.noAnswer(.createNetwork, after: .milliseconds(50))) {
            try await calling.value
        }
    }

    @Test func aHealthyCallDoesNotWaitForAnother() async throws {
        let calls = VmnetCalls(timing: Self.timing)
        async let slow = calls.call(.createNetwork, within: .seconds(1)) { (answer: @escaping Answer) in
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(30)) { answer(.success(1)) }
        }
        let quick = try await calls.call(.startInterface, within: .seconds(1)) { (answer: @escaping Answer) in
            answer(.success(2))
        }
        #expect(quick == 2)
        #expect(try await slow == 1)
    }

    @Test func aCallAfterOneThatPassedItsLimitFailsAtOnce() async throws {
        let calls = calls()
        let blocked = Blocked()
        defer { blocked.release() }
        _ = try await pastItsLimit(.milliseconds(20)) {
            try await calls.call(.createNetwork, within: .milliseconds(20), blocked.body(1))
        }
        let ran = Count()
        do throws(VmnetError) {
            _ = try await calls.call(.startInterface, within: .seconds(1)) { (answer: @escaping Answer) in
                ran.add()
                answer(.success(2))
            }
            Issue.record("the call ran")
        } catch .pending(let operation, let waited) {
            #expect(operation == .startInterface)
            #expect(waited >= .milliseconds(20))
        } catch {
            Issue.record("\(error)")
        }
        #expect(ran.value == 0)
    }

    @Test func aLateAnswerGoesToItsHandlerOnceAndEndsTheWait() async throws {
        let calls = calls()
        let blocked = Blocked()
        let late = Mutex<[Int]>([])
        _ = try await pastItsLimit(.milliseconds(20)) {
            try await calls.call(
                .createNetwork, within: .milliseconds(20), late: { value in late.withLock { $0.append(value) } },
                blocked.body(5))
        }
        blocked.release()
        #expect(late.withLock { $0 } == [5])
        let value = try await calls.call(.createNetwork, within: .seconds(1)) { (answer: @escaping Answer) in
            answer(.success(6))
        }
        #expect(value == 6)
    }

    @Test func oneCallAtATimeTriesAgainAfterTheProbeInterval() async throws {
        let calls = calls()
        let blocked = Blocked()
        defer { blocked.release() }
        _ = try await pastItsLimit(.milliseconds(20)) {
            try await calls.call(.createNetwork, within: .milliseconds(20), blocked.body(1))
        }
        clock.advance(by: .milliseconds(79))
        await #expect(throws: VmnetError.self, "not before a call may try again") {
            try await calls.call(.createNetwork, within: .seconds(1)) { (answer: @escaping Answer) in
                answer(.success(3))
            }
        }
        clock.advance(by: .milliseconds(1))
        let probe = Blocked()
        async let probing = calls.call(.createNetwork, within: .milliseconds(300), probe.body(2))
        try await eventually { clock.sleepers == 1 }
        await #expect(throws: VmnetError.self) {
            try await calls.call(.createNetwork, within: .seconds(1)) { (answer: @escaping Answer) in
                answer(.success(3))
            }
        }
        probe.release()
        #expect(try await probing == 2)
        let after = try await calls.call(.createNetwork, within: .seconds(1)) { (answer: @escaping Answer) in
            answer(.success(4))
        }
        #expect(after == 4)
    }

    @Test func theFifthUnansweredCallIsRefusedWithoutAProbe() async throws {
        let calls = calls()
        let blocked = Blocked()
        defer { blocked.release() }
        for _ in 0..<4 {
            _ = try await pastItsLimit(.milliseconds(10)) {
                try await calls.call(.createNetwork, within: .milliseconds(10), blocked.body(1))
            }
            clock.advance(by: .milliseconds(100))
        }
        let ran = Count()
        await #expect(throws: VmnetError.self) {
            try await calls.call(.createNetwork, within: .seconds(1)) { (answer: @escaping Answer) in
                ran.add()
                answer(.success(2))
            }
        }
        #expect(ran.value == 0)
    }

    @Test func aFailureAtOnceIsTriedOnceMore() async throws {
        let calls = VmnetCalls(timing: Self.timing)
        let attempts = Count()
        let value = try await calls.call(.createNetwork, within: .seconds(1)) { (answer: @escaping Answer) in
            attempts.add()
            answer(
                attempts.value == 1
                    ? .failure(.refused(.createNetwork, status: vmnet_return_t.VMNET_FAILURE.rawValue)) : .success(8))
        }
        #expect(value == 8)
        #expect(attempts.value == 2)

        let again = Count()
        await #expect(throws: VmnetError.refused(.createNetwork, status: vmnet_return_t.VMNET_FAILURE.rawValue)) {
            try await calls.call(.createNetwork, within: .seconds(1)) { (answer: @escaping Answer) in
                again.add()
                answer(.failure(.refused(.createNetwork, status: vmnet_return_t.VMNET_FAILURE.rawValue)))
            }
        }
        #expect(again.value == 2)
    }

    @Test func aCallPastItsLimitIsNotTriedAgain() async throws {
        let calls = calls()
        let blocked = Blocked()
        defer { blocked.release() }
        let attempts = Count()
        let result = try await pastItsLimit(.milliseconds(20)) {
            try await calls.call(.createNetwork, within: .milliseconds(20)) { (answer: @escaping Answer) in
                attempts.add()
                blocked.body(1)(answer)
            }
        }
        #expect(throws: VmnetError.noAnswer(.createNetwork, after: .milliseconds(20))) { try result.get() }
        #expect(attempts.value == 1)
    }

    final class Network: Sendable {}

    // vmnet's stop goes on without its caller, and the interface's network lives until it ends.
    @Test func aStopReturnsAtOnceAndKeepsTheNetworkUntilItEnds() async throws {
        let calls = calls()
        var network: Network? = Network()
        weak let kept = network
        calls.stop(keeping: network, within: .milliseconds(300)) { _ in }
        network = nil
        try await eventually { clock.sleepers == 1 }
        #expect(kept != nil)
        clock.advance(by: .milliseconds(300))
        try await eventually(timeout: .seconds(5)) { kept == nil }
    }

    // The bodies block threads of the calls' own queue, not Swift's: more of them than Swift's pool has threads.
    @Test func swiftTasksGoOnWhileBodiesBlock() async throws {
        let calls = VmnetCalls(timing: VmnetCalls.Timing(probeAfter: .seconds(60)))
        let bodies = ProcessInfo.processInfo.activeProcessorCount + 1
        let gate = DispatchSemaphore(value: 0)
        let entered = Mutex(0)
        let opened = Mutex(false)
        for _ in 0..<bodies {
            Task {
                _ = try? await calls.call(.createNetwork, within: .seconds(20)) { (answer: @escaping Answer) in
                    entered.withLock { $0 += 1 }
                    gate.wait()
                    answer(.success(1))
                }
            }
        }
        // Were they on Swift's threads, nothing below would run until this opens the gate.
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
            opened.withLock { $0 = true }
            for _ in 0..<bodies { gate.signal() }
        }
        try await eventually(every: .milliseconds(5)) { entered.withLock { $0 } == bodies }
        let finished = try await withThrowingTaskGroup(of: Int.self) { group in
            for index in 0..<64 {
                group.addTask {
                    try await Task.sleep(for: .milliseconds(1))
                    return index
                }
            }
            return try await group.reduce(0) { count, _ in count + 1 }
        }
        #expect(finished == 64)
        #expect(!opened.withLock { $0 })
        for _ in 0..<bodies { gate.signal() }
    }
}
