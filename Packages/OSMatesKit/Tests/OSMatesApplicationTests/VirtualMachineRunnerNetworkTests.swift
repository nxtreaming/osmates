import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// The host's network problems and the guest's readiness (ADR-0078).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineRunnerNetworkTests {
    let spec = Fixtures.spec()
    let engine = FakeEngine()
    let host = FakeHostNetwork([IPv4Address(0x0808_0808)])
    static let hung = HostNetworkProblem(step: .createNetwork, cause: .noAnswer(afterMilliseconds: 8000))

    func makeRunner(
        _ coordinator: FakeWorkerCoordinator, addressWithin: Duration = .seconds(5),
        readinessRecheck: Duration = .seconds(30), startNetworkWindow: Duration = .zero,
        heartbeatTimeout: Duration = .milliseconds(500), heartbeatInterval: Duration = .milliseconds(20),
        macTime: Date? = nil, probeTimeout: Duration? = .milliseconds(100),
        clock: any Clock<Duration> = SuspendingClock()
    ) -> VirtualMachineRunner {
        var timing = VirtualMachineRunner.Timing(
            guestAgentWait: .seconds(10), heartbeatInterval: heartbeatInterval, heartbeatTimeout: heartbeatTimeout,
            addressWithin: addressWithin, addressPoll: .milliseconds(10), addressRecheck: .milliseconds(20),
            readinessRecheck: readinessRecheck, startNetworkWindow: startNetworkWindow, clock: clock
        )
        if let probeTimeout { timing.probeTimeout = probeTimeout }
        if let macTime {
            timing.hostTime = { macTime }
        }
        return VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: host,
            retryDelays: [.milliseconds(20)], timing: timing, guestAgents: .success(FakeGuestAgent.packages))
    }

    func networks(_ coordinator: FakeWorkerCoordinator) -> [GuestNetwork] {
        coordinator.events.compactMap { if case .networkChanged(let network) = $0 { network } else { nil } }
    }

    func clocks(_ coordinator: FakeWorkerCoordinator) -> [GuestClock] {
        coordinator.events.compactMap { if case .clockChanged(let clock) = $0 { clock } else { nil } }
    }

    func running(
        _ spec: VirtualMachineSpec? = nil, addressWithin: Duration = .seconds(5),
        readinessRecheck: Duration = .seconds(30), startNetworkWindow: Duration = .zero,
        heartbeatTimeout: Duration = .milliseconds(500), heartbeatInterval: Duration = .milliseconds(20),
        macTime: Date? = nil, probeTimeout: Duration? = .milliseconds(100),
        clock: any Clock<Duration> = SuspendingClock(),
        before start: @escaping @Sendable (FakeGuestAgent) -> Void = { _ in }
    ) async throws -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>, FakeWorkerCoordinator) {
        let spec = spec ?? self.spec
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(
            coordinator, addressWithin: addressWithin, readinessRecheck: readinessRecheck,
            startNetworkWindow: startNetworkWindow, heartbeatTimeout: heartbeatTimeout,
            heartbeatInterval: heartbeatInterval, macTime: macTime, probeTimeout: probeTimeout, clock: clock)
        engine.prepareGuest = start
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }
        let machine = try #require(engine.machines.first)
        return (runner, machine, run, coordinator)
    }

    @Test func aNetworkThatDoesNotStartFailsTheMachineWithTheHostsReason() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        engine.fail(with: NetworkSetupError(Self.hung))

        await makeRunner(coordinator).run(MachineAssignment(spec: spec))

        let report = try #require(coordinator.workerReports.first)
        #expect(coordinator.workerReports.count == 1)
        #expect(report.state == .failed && report.worker == 77 && !report.endsWorker)
        guard case .network(let problem)? = report.startFailure else {
            Issue.record("\(String(describing: report.startFailure))")
            return
        }
        #expect(problem.firewall == host.firewall)
        #expect(problem.internet == .through(HostRoute(interface: "en1", isTunnel: false)))
        #expect(report.detail == problem.description)
    }

    // Virtualization.framework stops only a running or paused machine.
    @Test func aMachineStillStartingEndsItsWorker() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        engine.failStarts(
            with: NetworkSetupError(
                HostNetworkProblem(step: .startMachine, cause: .noAnswer(afterMilliseconds: 15_000))),
            staysRunning: true)
        let runner = makeRunner(coordinator)

        await runner.run(MachineAssignment(spec: spec))

        let report = try #require(coordinator.workerReports.last)
        #expect(report.state == .failed && report.endsWorker)
        guard case .network(let problem)? = report.startFailure else {
            Issue.record("\(String(describing: report.startFailure))")
            return
        }
        #expect(problem.step == .startMachine)
        #expect(await runner.stopEndsWorker)
        await runner.releaseMachine()
        #expect(await runner.machineIsRunning)
    }

    // The guest's lookup and the runner's wait for its answer count on one clock only the test moves: the verdict
    // comes once the lookup ends within the guest's budget, before the runner's wait would end. Heartbeats an hour
    // apart leave the guest monitor's and the heartbeat's waits standing.
    @Test(arguments: [false, true])
    func readinessUsesTheProductionDNSBudget(unavailable: Bool) async throws {
        let clock = ManualClock()
        let lookup: Duration = unavailable ? .seconds(60) : .milliseconds(5250)
        let (_, machine, run, coordinator) = try await running(
            heartbeatInterval: .seconds(3600), probeTimeout: nil, clock: clock
        ) { guest in
            guest.networkLookupDelay = lookup
            guest.clock = clock
            guest.holdsNetworkChecks = true
        }
        defer {
            machine.finish(with: .stopped)
            run.cancel()
        }
        let loops = 2
        try await eventually { machine.guest.heldNetworkChecks == 1 && clock.sleepers == loops + 1 }
        let timeout = try #require(machine.guest.networkCheckTimeouts.first)
        #expect(timeout == .seconds(6), "the runner must send the full production budget to the guest")
        machine.guest.holdsNetworkChecks = false
        try await eventually { clock.sleepers == loops + 2 }
        clock.advance(by: min(lookup, timeout))
        #expect(clock.sleepers == loops + 1, "the runner's wait outlasts the guest's budget")
        try await eventually { !networks(coordinator).isEmpty }
        #expect(clock.now.offset == min(lookup, timeout), "the runner's wait ended with the guest's answer")
        let elapsed = try #require(machine.guest.networkCheckDurations.first)
        if unavailable {
            guard case .noDNS? = networks(coordinator).first else {
                Issue.record("unavailable DNS must fail readiness: \(networks(coordinator))")
                return
            }
            #expect(elapsed >= timeout)
        } else {
            #expect(networks(coordinator) == [.connected])
            #expect(elapsed >= .milliseconds(5250))
            #expect(elapsed < timeout)
        }
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aConnectedGuestIsCheckedOnce() async throws {
        let (runner, machine, run, coordinator) = try await running(readinessRecheck: .milliseconds(30))
        try await eventually { networks(coordinator) == [.connected] }
        try await eventually { clocks(coordinator).count == 1 }
        #expect(machine.guest.clockSettings.count == 1)
        guard case .synced = clocks(coordinator).first else {
            Issue.record("\(clocks(coordinator))")
            return
        }
        let readiness = try #require(await runner.agentStatus().readiness)
        #expect(readiness.network == .connected && readiness.clock.isSynced)
        try await Task.sleep(for: .milliseconds(100))
        #expect(machine.guest.networkChecks == [["8.8.8.8:53"]])
        #expect(networks(coordinator) == [.connected])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func noAddressInTimeThenConnected() async throws {
        let (_, machine, run, coordinator) = try await running(addressWithin: .milliseconds(100)) { guest in
            guest.addresses = []
        }
        try await eventually { networks(coordinator) == [.noAddress] }
        machine.guest.addresses = [GuestAddress(interface: "eth0", address: "192.168.64.5")]
        try await eventually { networks(coordinator) == [.noAddress, .connected] }
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func anIsolatedGuestIsCheckedAgain() async throws {
        host.internet = HostRoute(interface: "utun4", isTunnel: true)
        let (_, machine, run, coordinator) = try await running(readinessRecheck: .milliseconds(50)) { guest in
            guest.probeOutcome = .timedOut
        }
        try await eventually {
            if case .isolated(let reason)? = networks(coordinator).first { reason.contains("utun4") } else { false }
        }
        machine.guest.probeOutcome = .connected
        try await eventually { networks(coordinator).last == .connected }
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aPauseHoldsTheAddressWait() async throws {
        let (_, machine, run, coordinator) = try await running(addressWithin: .milliseconds(200)) { guest in
            guest.addresses = []
        }
        machine.emit(.paused(.volumeFull(path: "/")))
        try await eventually { coordinator.reportedStates.last == .paused }
        try await Task.sleep(for: .milliseconds(400))
        #expect(networks(coordinator).isEmpty)
        machine.emit(.resumed)
        try await eventually { networks(coordinator) == [.noAddress] }
        machine.finish(with: .stopped)
        await run.value
    }

    // Shown from the start; the readiness waits for the agent, so that it has the clock read back.
    @Test func aMachineWithoutANetworkIsOffAndNotProbed() async throws {
        let (runner, machine, run, coordinator) = try await running(Fixtures.spec(network: nil))
        try await eventually { networks(coordinator) == [.off] }
        try await eventually { await runner.agentStatus().readiness != nil }
        let readiness = try #require(await runner.agentStatus().readiness)
        #expect(readiness.network == .off && readiness.clock.isSynced)
        #expect(clocks(coordinator).count == 1)
        #expect(machine.guest.networkChecks.isEmpty)
        #expect(networks(coordinator) == [.off])
        machine.finish(with: .stopped)
        await run.value
    }

    // The engine reports a restart; Virtualization.framework does not, and the agent connects again. Either way the
    // agent can start before DHCP answers.
    @Test(arguments: [true, false]) func aGuestThatRestartsIsCheckedAfresh(reported: Bool) async throws {
        let (runner, machine, run, coordinator) = try await running(addressWithin: .seconds(2))
        try await eventually { networks(coordinator) == [.connected] }
        let connections = machine.guestAgentConnections
        machine.guest.addresses = []
        if reported {
            machine.emit(.restarted(lastScreen: nil))
        }
        machine.guest.disconnect()
        try await eventually { machine.guestAgentConnections > connections && machine.guest.isConnected }
        try await eventually { await runner.agentStatus().readiness == nil }

        try await Task.sleep(for: .milliseconds(200))
        #expect(await runner.agentStatus().readiness == nil)
        #expect(networks(coordinator) == [.connected])
        machine.guest.addresses = [GuestAddress(interface: "eth0", address: "192.168.64.5")]
        try await eventually { await runner.agentStatus().readiness?.network == .connected }
        #expect(networks(coordinator) == [.connected])
        #expect(machine.guest.networkChecks.count == 2)
        machine.finish(with: .stopped)
        await run.value
    }

    // The Mac's time stands still, so the read-back's round trip adds nothing; the read waits as long as the suite does.
    @Test func aClockTheGuestMovesAfterTheSetDrifts() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let (runner, machine, run, coordinator) = try await running(heartbeatTimeout: .seconds(3600), macTime: now) {
            $0.macTime = { now }
            $0.clockOffset = .seconds(3)
        }
        try await eventually { await runner.agentStatus().readiness != nil }
        guard case .drifted(let offset?, let reason, nil)? = clocks(coordinator).first else {
            Issue.record("\(clocks(coordinator))")
            return
        }
        #expect(offset == .milliseconds(3000))
        #expect(reason.contains("time service"))
        let warning = try #require(await runner.agentStatus().readiness?.warning)
        #expect(warning.description.contains("the guest's clock: 3.0 s off"))
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aClockThatCouldNotBeSetDrifts() async throws {
        let (_, machine, run, coordinator) = try await running { $0.refuseClockSettings(1) }
        try await eventually { !clocks(coordinator).isEmpty }
        guard case .drifted(_, let reason, let setError?)? = clocks(coordinator).first else {
            Issue.record("\(clocks(coordinator))")
            return
        }
        // OSMates' reason, and the agent's error apart from it (ADR-0102).
        #expect(reason == "it could not be set")
        #expect(setError.contains("did not answer"))
        machine.finish(with: .stopped)
        await run.value
    }

    // A request in flight when a snapshot holds the guest is asked again after the hold, not taken as the guest's
    // failure.
    @Test func aSnapshotHoldsTheCheck() async throws {
        let (runner, machine, run, coordinator) = try await running { $0.holdsNetworkChecks = true }
        try await eventually { machine.guest.networkChecks.count == 1 }
        machine.holdSnapshots()
        let snapshot = Task {
            try await runner.snapshot(into: FileManager.default.temporaryDirectory, includingMemory: false).isWhole
        }
        try await eventually { machine.snapshots.count == 1 }
        // Past the request's limit of heartbeatTimeout and probeTimeout.
        try await Task.sleep(for: .milliseconds(800))
        #expect(networks(coordinator).isEmpty)
        machine.guest.holdsNetworkChecks = false
        machine.releaseSnapshots()
        _ = try await snapshot.value
        try await eventually { networks(coordinator) == [.connected] }
        #expect(machine.guest.networkChecks.count == 2)
        machine.finish(with: .stopped)
        await run.value
    }

    static let hostOnlySpec = Fixtures.spec(
        network: .vmnet(
            network: NetworkSpec(name: "lab", mode: .hostOnly), ownership: .worker,
            macAddress: .randomLocallyAdministered()))

    // Its lease from the network's DHCP shows the link; the Mac's name servers are off its path, so it is not probed,
    // nor again (ADR-0148).
    @Test func aHostOnlyGuestWithAnAddressIsHostOnly() async throws {
        let (runner, machine, run, coordinator) = try await running(
            Self.hostOnlySpec, readinessRecheck: .milliseconds(30)
        ) { guest in
            guest.addresses = [GuestAddress(interface: "eth0", address: "192.168.66.3")]
        }
        try await eventually { networks(coordinator) == [.hostOnly(network: "lab")] }
        let reads = machine.guest.infoRequests
        try await Task.sleep(for: .milliseconds(150))
        #expect(machine.guest.infoRequests == reads)
        #expect(machine.guest.networkChecks.isEmpty)
        #expect(networks(coordinator) == [.hostOnly(network: "lab")])
        let readiness = try #require(await runner.agentStatus().readiness)
        #expect(readiness.network == .hostOnly(network: "lab") && !readiness.network.warns)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aHostOnlyGuestWithoutAnAddressWarns() async throws {
        let (_, machine, run, coordinator) = try await running(Self.hostOnlySpec, addressWithin: .milliseconds(100)) {
            guest in
            guest.addresses = []
        }
        try await eventually { networks(coordinator) == [.noAddress] }
        #expect(GuestNetwork.noAddress.warns)
        machine.guest.addresses = [GuestAddress(interface: "eth0", address: "192.168.66.3")]
        try await eventually { networks(coordinator) == [.noAddress, .hostOnly(network: "lab")] }
        #expect(machine.guest.networkChecks.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aLostNetworkIsCheckedAgain() async throws {
        let (_, machine, run, coordinator) = try await running()
        try await eventually { networks(coordinator) == [.connected] }
        machine.emit(.networkLost("x"))
        try await eventually { networks(coordinator) == [.connected, .lost(reason: "x"), .connected] }
        #expect(machine.guest.networkChecks.count == 2)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aRejoinOnANewNetworkIsCheckedAgain() async throws {
        let spec = Fixtures.sharedNetworkSpec()
        let (runner, machine, run, coordinator) = try await running(spec)
        try await eventually { networks(coordinator) == [.connected] }
        coordinator.replaceSharedNetwork(with: NetworkLease(networkName: "lab"))
        await runner.rejoin()
        try await eventually { machine.guest.networkChecks.count == 2 }
        machine.finish(with: .stopped)
        await run.value
    }

    // After a restore the guest's link is down for 2 seconds and the guest renews its address: no internet meanwhile is
    // checked again, not recorded.
    @Test func aRestoredGuestIsCheckedAgainUntilItsLinkReturns() async throws {
        var spec = spec
        spec.savedState = .snapshot(URL(filePath: "/tmp/snapshot", directoryHint: .isDirectory))
        spec.savedNetworkPath = .direct
        let (_, machine, run, coordinator) = try await running(spec) { $0.probeOutcome = .timedOut }
        try await eventually { machine.guest.networkChecks.count >= 3 }
        #expect(networks(coordinator).isEmpty)
        machine.guest.probeOutcome = .connected
        try await eventually { networks(coordinator) == [.connected] }
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aRestoredGuestStillIsolatedAfterTheAddressWindowIsRecorded() async throws {
        var spec = spec
        spec.savedState = .snapshot(URL(filePath: "/tmp/snapshot", directoryHint: .isDirectory))
        spec.savedNetworkPath = .direct
        let (_, machine, run, coordinator) = try await running(spec, addressWithin: .seconds(3)) {
            $0.probeOutcome = .timedOut
        }
        try await eventually { machine.guest.networkChecks.count >= 2 }
        #expect(networks(coordinator).isEmpty)
        try await eventually(timeout: .seconds(30)) { !networks(coordinator).isEmpty }
        guard case .isolated? = networks(coordinator).first else {
            Issue.record("\(networks(coordinator))")
            return
        }
        machine.finish(with: .stopped)
        await run.value
    }

    // A guest that started on its network, then moved: a check while its link is down is not recorded.
    @Test func aGuestMovedToANewNetworkIsCheckedAgainUntilItsLinkReturns() async throws {
        let spec = Fixtures.sharedNetworkSpec()
        let (runner, machine, run, coordinator) = try await running(spec)
        try await eventually { networks(coordinator) == [.connected] }
        let checked = try #require(await runner.agentStatus().readiness?.checkedAt)
        machine.guest.probeOutcome = .timedOut
        coordinator.replaceSharedNetwork(with: NetworkLease(networkName: "lab"))
        await runner.rejoin()
        try await eventually { machine.guest.networkChecks.count >= 4 }
        #expect(networks(coordinator) == [.connected])
        machine.guest.probeOutcome = .connected
        try await eventually { await runner.agentStatus().readiness.map { $0.checkedAt > checked } == true }
        let checks = machine.guest.networkChecks.count
        try await Task.sleep(for: .milliseconds(100))
        #expect(machine.guest.networkChecks.count == checks, "a connected guest is not probed again")
        #expect(networks(coordinator) == [.connected])
        machine.finish(with: .stopped)
        await run.value
    }

    // osmatesd could not make the shared network again: the network is lost, and the next rejoin tries again.
    @Test func aRejoinWithoutALeaseTriesAgain() async throws {
        let spec = Fixtures.sharedNetworkSpec()
        let (runner, machine, run, coordinator) = try await running(spec)
        try await eventually { networks(coordinator) == [.connected] }
        var refused = MachineAssignment(spec: spec)
        refused.networkProblem = Self.hung
        coordinator.answerRejoins(with: refused)
        let rejoin = Task { await runner.rejoin() }
        try await eventually { coordinator.rejoins.count >= 2 }
        guard case .lost(let reason)? = networks(coordinator).last else {
            Issue.record("\(networks(coordinator))")
            return
        }
        #expect(reason.contains("did not answer within 8 seconds"))
        #expect(coordinator.reports.contains { $0.detail?.hasPrefix("Network connection lost: The network") == true })
        coordinator.answerRejoins(with: MachineAssignment(spec: spec, sharedNetwork: NetworkLease(networkName: "lab")))
        await rejoin.value
        machine.finish(with: .stopped)
        await run.value
    }
}

// ADR-0104: what a start that failed reports for osmatesd to word, and a NAT attachment Virtualization.framework
// disconnects as the machine starts.
extension VirtualMachineRunnerNetworkTests {
    @Test(arguments: [StartFailure.machineLimit, .noRoom(volume: "Macintosh HD", available: nil)])
    func aStartTheEngineRefusedReportsWhy(_ failure: StartFailure) async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        engine.failStarts(with: failure, staysRunning: false)

        await makeRunner(coordinator).run(MachineAssignment(spec: spec))

        let report = try #require(coordinator.workerReports.last)
        #expect(report.state == .failed && report.startFailure == failure)
        #expect(report.detail == failure.description)
    }

    @Test func anAttachmentDisconnectedAtTheStartNamesTheHostsCause() async throws {
        let (_, machine, run, coordinator) = try await running(startNetworkWindow: .seconds(15))
        machine.emit(.networkLost("The network attachment failed (VZErrorDomain 7)"))
        // The readiness check that follows the loss can report the guest's network again.
        func lost() -> String? {
            networks(coordinator).lazy.compactMap { if case .lost(let reason) = $0 { reason } else { nil } }.first
        }
        try await eventually { lost() != nil }
        let reason = try #require(lost())
        #expect(reason.contains("Apple Virtualization disconnected the machine's network as it started"))
        #expect(reason.contains("The Mac's firewall"))
        machine.finish(with: .stopped)
        await run.value
    }
}
