import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// While a machine has routes, its worker has the agent install the authority on each connection and when routes name
// one anew, holds a program's start for the answer up to `trustWait`, and never removes it by itself (ADR-0160 point 7).
@Suite(.timeLimit(.minutes(1))) struct RunnerTrustTests {
    let engine = FakeEngine()
    static let routes = CredentialRoutes(
        port: 49_200, hosts: [CredentialHost(name: "api.github.com")], authority: Data([1]), revocationList: Data([2]))
    static let install = GuestTrustRequest.install(authority: Data([1]), approve: false)

    func running(
        trustWait: Duration = .seconds(30), before start: @escaping @Sendable (FakeGuestAgent) -> Void = { _ in }
    ) async throws -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>) {
        let spec = Fixtures.spec(name: "dev")
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            retryDelays: [.milliseconds(1)],
            timing: VirtualMachineRunner.Timing(
                guestAgentWait: .seconds(10), heartbeatInterval: .milliseconds(20),
                heartbeatTimeout: .milliseconds(500), startNetworkWindow: .zero, trustWait: trustWait),
            guestAgents: .success(FakeGuestAgent.packages))
        engine.prepareGuest = start
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates.contains(.running) }
        let machine = try #require(engine.machines.last)
        try await eventually { await runner.agentStatus().identity != nil }
        return (runner, machine, run)
    }

    func eventually(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !(await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await condition())
    }

    @Test func installsWhenRoutesAppearAndOnEachConnection() async throws {
        let (runner, machine, run) = try await running()
        #expect(machine.guest.trustRequests.isEmpty)
        try await runner.setCredentialRoutes(Self.routes)
        try await eventually { machine.guest.trustRequests == [Self.install] }
        try await eventually { await runner.agentStatus().trust == .trusted }

        // The same authority again asks nothing; a new connection, as after an update or a revert, does.
        try await runner.setCredentialRoutes(Self.routes)
        machine.guest.restartAgent()
        try await eventually { machine.guestAgentConnections >= 2 }
        try await eventually { machine.guest.trustRequests == [Self.install, Self.install] }
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func routesThatGoLeaveTheAuthorityTrusted() async throws {
        let (runner, machine, run) = try await running()
        try await runner.setCredentialRoutes(Self.routes)
        try await eventually { machine.guest.trustRequests.count == 1 }
        try await runner.setCredentialRoutes(nil)
        try await Task.sleep(for: .milliseconds(200))
        #expect(machine.guest.trustRequests == [Self.install])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aProgramsStartWaitsForTheAnswer() async throws {
        let (runner, machine, run) = try await running(before: { $0.answerTrust(after: .seconds(1)) })
        try await runner.setCredentialRoutes(Self.routes)
        let started = ContinuousClock.now
        _ = try await runner.guest(
            .startProcess(GuestProcessRequest(["true"]), id: GuestProcessID.makeProcess(), again: false))
        #expect(ContinuousClock.now - started >= .milliseconds(800))
        #expect(await runner.agentStatus().trust == .trusted)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aProgramsStartWaitsNoLongerThanTheWait() async throws {
        let (runner, machine, run) = try await running(
            trustWait: .milliseconds(200), before: { $0.answerTrust(after: .seconds(20)) })
        try await runner.setCredentialRoutes(Self.routes)
        let started = ContinuousClock.now
        _ = try await runner.guest(
            .startProcess(GuestProcessRequest(["true"]), id: GuestProcessID.makeProcess(), again: false))
        #expect(ContinuousClock.now - started < .seconds(5))
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aGuestThatCantTrustItSaysWhy() async throws {
        let (runner, machine, run) = try await running(before: {
            $0.answerTrust(failure: .guestFeatureUnavailable("the guest has neither tool"))
        })
        try await runner.setCredentialRoutes(Self.routes)
        try await eventually {
            await runner.agentStatus().trust == .unavailable(reason: "the guest has neither tool")
        }
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func forwardsThePersonsApprovalAndRemoval() async throws {
        let (runner, machine, run) = try await running(before: { $0.answerTrust(.awaitingApproval) })
        let approve = GuestTrustRequest.install(authority: Data([1]), approve: true)
        #expect(try await runner.setTrust(approve) == .awaitingApproval)
        #expect(try await runner.setTrust(.remove) == .removed)
        #expect(machine.guest.trustRequests == [approve, .remove])
        #expect(await runner.agentStatus().trust == .removed)
        machine.finish(with: .stopped)
        await run.value
    }
}
