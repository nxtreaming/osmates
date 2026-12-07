import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// A network the run makes for itself follows the Mac's uplink: a VPN turned on or off while the machine runs makes it
// join a network made for the new one, and nothing else does (ADR-0078 point 12, amended).
@Suite(.timeLimit(.minutes(1))) struct RunnerUplinkTests {
    let engine = FakeEngine()
    let host = FakeHostNetwork([IPv4Address(0x0808_0808)])
    static let wifi = HostRoute(interface: "en0", isTunnel: false)
    static let vpn = HostRoute(interface: "utun4", isTunnel: true)

    func makeRunner(_ coordinator: FakeWorkerCoordinator, spec: VirtualMachineSpec, poll: Duration)
        -> VirtualMachineRunner
    {
        VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: host,
            retryDelays: [.milliseconds(20)],
            timing: VirtualMachineRunner.Timing(
                guestAgentWait: .seconds(10), heartbeatInterval: .milliseconds(20),
                heartbeatTimeout: .milliseconds(500), addressWithin: .seconds(5), addressPoll: .milliseconds(10),
                addressRecheck: .milliseconds(20), readinessRecheck: .seconds(30), probeTimeout: .milliseconds(100),
                startNetworkWindow: .zero, lossJoinEvery: .milliseconds(10), uplinkSettle: .milliseconds(10),
                uplinkPoll: poll),
            guestAgents: .success(FakeGuestAgent.packages), egress: FakeEgressControl(), egressLog: FakeEgressLog())
    }

    func running(_ spec: VirtualMachineSpec, poll: Duration = .seconds(30)) async throws
        -> (FakeMachine, Task<Void, Never>, FakeWorkerCoordinator)
    {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator, spec: spec, poll: poll)
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates.contains(.running) }
        try await eventually { host.pathWatchers == 1 }
        return (try #require(engine.machines.first), run, coordinator)
    }

    @Test func aVPNTurnedOnAndOffJoinsANetworkForEach() async throws {
        host.moveInternet(to: Self.wifi)
        let (machine, run, _) = try await running(Fixtures.spec())

        host.moveInternet(to: Self.vpn, mtu: 1420)
        try await eventually { machine.reconnections.count == 1 }
        host.moveInternet(to: Self.wifi)
        try await eventually { machine.reconnections.count == 2 }

        machine.finish(with: .stopped)
        await run.value
        // The run cancels its uplink watch without waiting for it to let the path monitor go.
        try await eventually { host.pathWatchers == 0 }
    }

    @Test func aPathChangeThatKeepsTheUplinkJoinsNothing() async throws {
        host.moveInternet(to: Self.wifi)
        let (machine, run, _) = try await running(Fixtures.spec())

        host.moveInternet(to: HostRoute(interface: "en1", isTunnel: false))
        host.moveInternet(to: Self.wifi)
        try await Task.sleep(for: .milliseconds(200))

        #expect(machine.reconnections.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    // A link keeps the MTU it started with, so a new MTU on the same route would only cost the guest its address.
    @Test func aNewMTUOnTheSameRouteJoinsNothing() async throws {
        host.moveInternet(to: Self.wifi, mtu: 1500)
        let (machine, run, _) = try await running(Fixtures.spec(), poll: .milliseconds(20))

        host.moveInternet(to: Self.wifi, mtu: 1492)
        host.moveInternet(to: Self.vpn, mtu: 1420)
        try await eventually { machine.reconnections.count == 1 }
        host.moveInternet(to: Self.vpn, mtu: 1380)
        try await Task.sleep(for: .milliseconds(200))

        #expect(machine.reconnections.count == 1)
        #expect(host.internetMTU() == 1380)
        machine.finish(with: .stopped)
        await run.value
    }

    // The path monitor may say nothing; the read every poll still finds the tunnel.
    @Test func theRouteIsReadAgainWithoutAPathChange() async throws {
        host.moveInternet(to: Self.wifi)
        let (machine, run, _) = try await running(Fixtures.spec(), poll: .milliseconds(50))

        host.internet = Self.vpn
        try await eventually { machine.reconnections.count == 1 }

        machine.finish(with: .stopped)
        await run.value
    }

    @Test func osmatesdsNetworksAndHostOnlyOnesDoNotFollow() async throws {
        host.moveInternet(to: Self.wifi)
        let spec = Fixtures.sharedNetworkSpec()
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator, spec: spec, poll: .milliseconds(20))
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates.contains(.running) }
        let machine = try #require(engine.machines.first)

        host.moveInternet(to: Self.vpn)
        try await Task.sleep(for: .milliseconds(200))

        #expect(host.pathWatchers == 0)
        #expect(machine.reconnections.isEmpty)
        #expect(
            !VirtualMachineRunner.followsUplink(
                .vmnet(
                    network: NetworkSpec(name: "lab", mode: .hostOnly), ownership: .worker,
                    macAddress: .randomLocallyAdministered())))
        #expect(
            !VirtualMachineRunner.followsUplink(
                .vmnet(
                    network: NetworkSpec(name: "x", externalInterface: "utun2"), ownership: .worker,
                    macAddress: .randomLocallyAdministered())))
        #expect(
            VirtualMachineRunner.followsUplink(
                .vmnet(network: NetworkSpec(name: "x"), ownership: .worker, macAddress: .randomLocallyAdministered())))
        #expect(!VirtualMachineRunner.followsUplink(nil))
        machine.finish(with: .stopped)
        await run.value
    }

    // A direct run narrowed to Blocked has no attachment to move.
    @Test func aDetachedRunJoinsNoNewUplink() async throws {
        host.moveInternet(to: Self.wifi)
        let spec = Fixtures.spec()
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator, spec: spec, poll: .seconds(30))
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates.contains(.running) }
        let machine = try #require(engine.machines.first)
        _ = try await runner.applyEgress(.blocked)

        host.moveInternet(to: Self.vpn)
        try await Task.sleep(for: .milliseconds(200))

        #expect(machine.reconnections.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }
}
