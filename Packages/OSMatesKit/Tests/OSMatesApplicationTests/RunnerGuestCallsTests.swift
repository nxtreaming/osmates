import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// The worker tells each connection the machine's notice before its first host/next, relays programs' calls within
// the rate one at a time, and relays nothing for an osmatesd of another build (ADR-0131).
@Suite(.timeLimit(.minutes(1))) struct RunnerGuestCallsTests {
    let engine = FakeEngine()
    let spec = Fixtures.spec(name: "dev")
    static let notice = GuestNotice(
        sequence: 4,
        revert: GuestNotice.Revert(
            snapshot: nil, name: nil, takenAt: nil, includesMemory: false,
            at: Date(timeIntervalSince1970: 1_790_000_000),
            by: nil, booted: true))

    func makeRunner(_ coordinator: FakeWorkerCoordinator) -> VirtualMachineRunner {
        VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            retryDelays: [.milliseconds(1)],
            timing: VirtualMachineRunner.Timing(
                guestAgentWait: .seconds(10), heartbeatInterval: .milliseconds(20),
                heartbeatTimeout: .milliseconds(200), agentLostAfter: .milliseconds(100),
                unresponsiveAfter: .milliseconds(200), snapshotShownAfter: .seconds(30), snapshotWait: .seconds(1)),
            guestAgents: .success(FakeGuestAgent.packages))
    }

    func running(notice: GuestNotice? = Self.notice) async throws
        -> (VirtualMachineRunner, FakeWorkerCoordinator, Task<Void, Never>)
    {
        let coordinator = FakeWorkerCoordinator(
            assignment: MachineAssignment(spec: spec, guestNotice: notice))
        let runner = makeRunner(coordinator)
        let assignment = MachineAssignment(spec: spec, guestNotice: notice)
        let run = Task { await runner.run(assignment) }
        try await eventually(timeout: .seconds(20)) { !calls.order.isEmpty }
        return (runner, coordinator, run)
    }

    // The agent of the machine the run made.
    var calls: FakeHostCalls {
        engine.machines.last?.guest.hostCalls ?? FakeHostCalls()
    }

    static func call(_ action: GuestHostAction = .status) -> GuestHostCall {
        let id = String(UUID().uuidString.filter(\.isHexDigit).prefix(32))
        return GuestHostCall(
            id: GuestHostCallID(id)!, action: action,
            caller: GuestCaller(account: "root", accountID: "0", processID: 1, image: "sh", isAdministrator: true))
    }

    func stop(_ run: Task<Void, Never>) async throws {
        engine.machines.last?.finish(with: .stopped)
        try await value(of: run)
    }

    @Test func theNoticeGoesBeforeTheFirstHostNext() async throws {
        let (_, _, run) = try await running()
        try await eventually(timeout: .seconds(20)) { calls.order.contains("next") }
        let order = calls.order
        #expect(order.first == "notice")
        #expect(calls.notices == [Self.notice])
        try await stop(run)
    }

    @Test func relaysACallAndAnswersTheAgent() async throws {
        let (_, coordinator, run) = try await running()
        let call = Self.call(.snapshot(name: "t1", memory: false))
        coordinator.guestAnswer.withLock { $0 = { _ in GuestHostAnswer(.done, "Took t1.") } }
        calls.queue(call)
        try await eventually(timeout: .seconds(20)) { !calls.answers.isEmpty }
        #expect(coordinator.guestCalls.withLock { $0 } == [call])
        #expect(calls.answers.first?.0 == call.id)
        #expect(calls.answers.first?.1 == GuestHostAnswer(.done, "Took t1."))
        try await stop(run)
    }

    @Test func aNilAnswerLeavesTheAgentToOsmatesd() async throws {
        let (_, coordinator, run) = try await running()
        coordinator.guestAnswer.withLock { $0 = { _ in nil } }
        calls.queue(Self.call(.revert(snapshot: "t1")))
        try await eventually(timeout: .seconds(20)) { coordinator.guestCalls.withLock { $0.count } == 1 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(calls.answers.isEmpty)
        try await stop(run)
    }

    @Test func theEleventhCallInAMinuteIsRefusedByTheWorker() async throws {
        let (_, coordinator, run) = try await running()
        for _ in 0..<11 {
            calls.queue(Self.call())
        }
        try await eventually(timeout: .seconds(20)) { calls.answers.count == 11 }
        #expect(coordinator.guestCalls.withLock { $0.count } == 10, "the eleventh never reaches osmatesd")
        let last = try #require(calls.answers.last?.1)
        #expect(last.status == .refused && last.message.contains("10 times in the last minute"))
        try await stop(run)
    }

    @Test func aForeignWorkerAnswersItselfAndRelaysNothing() {
        let now = ContinuousClock.now
        var rate = GuestCallRate(at: now)
        let refusal = VirtualMachineRunner.refusal(otherBuild: "0.2.99", rate: &rate, at: now)
        #expect(refusal == GuestHostAnswer.refused(GuestHostWords.updating))
        for _ in 0..<GuestCallRate.capacity {
            #expect(VirtualMachineRunner.refusal(otherBuild: nil, rate: &rate, at: now) == nil, "nothing was taken")
        }
    }

    @Test func theRefusalPastTheRateSaysWhenToAskAgainInWholeSeconds() {
        #expect(GuestHostWords.limited(retryAfter: .milliseconds(4500)).contains("in 5 seconds"))
        #expect(GuestHostWords.limited(retryAfter: .milliseconds(200)).hasSuffix("in 1 second."))
        #expect(GuestHostWords.limited(retryAfter: .seconds(4)).contains("in 4 seconds"))
    }

    @Test func osmatesdUnreachableSaysItIsNotAnswering() async throws {
        let (runner, coordinator, run) = try await running()
        coordinator.guestAnswer.withLock { $0 = { _ in throw ServiceError.controlFailed("no osmatesd") } }
        #expect(await runner.relay(Self.call()) == GuestHostAnswer.refused(GuestHostWords.notAnswering))
        try await stop(run)
    }

    @Test func eachConnectionGetsTheNoticeBeforeItsFirstHostNext() async throws {
        let (_, _, run) = try await running()
        try await eventually(timeout: .seconds(20)) { calls.order.contains("next") }
        let machine = try #require(engine.machines.last)
        machine.guest.disconnect()
        try await eventually(timeout: .seconds(20)) { machine.guestAgentConnections == 2 }
        try await eventually(timeout: .seconds(20)) {
            let order = calls.order
            guard let second = order.lastIndex(of: "notice"), order.firstIndex(of: "notice") != second else {
                return false
            }
            return order[second...].contains("next")
        }
        #expect(calls.notices == [Self.notice, Self.notice])
        try await stop(run)
    }

    @Test func anAgentOfAnotherBuildGetsNoNoticeAndNoNextUntilTheAppsServes() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec, guestNotice: Self.notice))
        let runner = makeRunner(coordinator)
        engine.prepareGuest = { guest in
            guest.identity = FakeGuestAgent.identity(FakeGuestAgent.build(0x01))
            guest.holdUpdates()
        }
        let run = Task { await runner.run(MachineAssignment(spec: spec, guestNotice: Self.notice)) }
        try await eventually(timeout: .seconds(20)) { await runner.agentStatus().update != nil }
        try await Task.sleep(for: .milliseconds(200))
        #expect(calls.order.isEmpty, "\(calls.order)")
        let machine = try #require(engine.machines.last)
        machine.guest.releaseUpdates()
        try await eventually(timeout: .seconds(20)) { calls.order.contains("next") }
        #expect(machine.guest.identity == FakeGuestAgent.identity())
        #expect(calls.order.first == "notice")
        #expect(calls.notices == [Self.notice])
        try await stop(run)
    }

    @Test func takesOneCallAtATime() async throws {
        let (_, coordinator, run) = try await running()
        let held = Locked<CheckedContinuation<Void, Never>?>(nil)
        coordinator.guestAnswer.withLock {
            $0 = { _ in
                await withCheckedContinuation { continuation in held.withLock { $0 = continuation } }
                return GuestHostAnswer(.done, "Done.")
            }
        }
        calls.queue(Self.call())
        calls.queue(Self.call())
        try await eventually(timeout: .seconds(20)) { held.value != nil }
        let asked = calls.order.count
        try await Task.sleep(for: .milliseconds(200))
        #expect(coordinator.guestCalls.withLock { $0.count } == 1, "the second waits for the first's answer")
        #expect(calls.order.count == asked, "no host/next while a call is relayed")
        #expect(calls.answers.isEmpty)

        held.withLock { $0.take() }?.resume()
        try await eventually(timeout: .seconds(20)) { calls.answers.count == 1 && held.value != nil }
        #expect(coordinator.guestCalls.withLock { $0.count } == 2)
        held.withLock { $0.take() }?.resume()
        try await eventually(timeout: .seconds(20)) { calls.answers.count == 2 }
        try await stop(run)
    }

    @Test func aMachineWithNoNoticeSendsSequence0BeforeTheFirstHostNext() async throws {
        let (_, _, run) = try await running(notice: nil)
        try await eventually(timeout: .seconds(20)) { calls.order.contains("next") }
        #expect(calls.order.first == "notice")
        #expect(calls.notices == [GuestNotice()])
        try await stop(run)
    }
}
