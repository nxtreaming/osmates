import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// A program's revert answers between the save and the turn off; every revert raises the guest's notice; a restart
// stops, then starts once the worker ended, unless someone else's request came between (ADR-0131).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineSupervisorGuestTests {
    let world = AgentWorld()

    var supervisor: VirtualMachineSupervisor { world.supervisor }
    var control: FakeMachineControl { world.control }

    func running() async throws -> MachineConfiguration {
        let machine = try await world.machine()
        try await world.run(machine)
        return machine
    }

    func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !(try await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    func guestSnapshot(_ machine: MachineConfiguration, _ name: String = "t1") async throws -> SnapshotRecord {
        try await supervisor.takeSnapshot(
            of: machine, origin: .guest(account: "root"), named: name, includingMemory: false)
    }

    func notice(_ machine: MachineConfiguration) async throws -> GuestNotice? {
        try await world.library.machine(named: machine.name).guestNotice
    }

    @Test func aGuestRevertSavesFirstThenAnswersThenTurnsOff() async throws {
        let machine = try await running()
        let target = try await guestSnapshot(machine)
        control.guestOrder.withLock { $0 = [] }
        let saved = Locked(false)

        let revert = Task {
            try await supervisor.revertForGuest(machine, to: target) { savedFirst in
                saved.withLock { $0 = savedFirst }
                _ = await supervisor.answerGuest(
                    GuestHostCallID(String(repeating: "a", count: 32))!, GuestHostAnswer(.done, "Reverting dev to t1."),
                    on: machine.id, within: .seconds(3))
            }
        }
        try await eventually { control.powerOffCount > 0 }
        world.launcher.exit(7)
        _ = try await revert.value

        #expect(control.guestOrder.withLock { $0 } == ["snapshot", "answerGuest", "powerOff"])
        #expect(saved.value)
        let records = try await supervisor.snapshotRecords(of: "dev")
        #expect(records.contains { $0.origin == .beforeGuestRevert(target: "t1") })
        #expect(!records.contains { $0.origin.kind == .beforeRevert })
    }

    @Test func anAnswerThatTakesOver3SecondsDoesNotHoldTheRevert() async throws {
        let machine = try await running()
        let target = try await guestSnapshot(machine)
        control.guestAnswerDelay.withLock { $0 = .seconds(30) }
        let started = ContinuousClock.now

        let revert = Task {
            try await supervisor.revertForGuest(machine, to: target) { _ in
                _ = await supervisor.answerGuest(
                    GuestHostCallID(String(repeating: "b", count: 32))!, GuestHostAnswer(.done, "Reverting"),
                    on: machine.id, within: .milliseconds(300))
            }
        }
        try await eventually { control.powerOffCount > 0 }
        #expect(ContinuousClock.now - started < .seconds(10))
        world.launcher.exit(7)
        _ = try await revert.value
    }

    @Test func everyRevertRaisesTheNoticeWhoeverAsked() async throws {
        let machine = try await world.machine()
        _ = try await supervisor.createSnapshot(of: "dev", named: "p1", includingMemory: false)
        _ = try await supervisor.revert("dev", to: "p1")
        #expect(try await notice(machine)?.sequence == 1)
        #expect(try await notice(machine)?.revert?.by == .person)
        #expect(try await notice(machine)?.revert?.name == "p1")

        _ = try await RevertContext.$by.withValue(.agent) { try await supervisor.revert("dev", to: "p1") }
        #expect(try await notice(machine)?.sequence == 2)
        #expect(try await notice(machine)?.revert?.by == .agent)

        let target = try await guestSnapshot(machine)
        _ = try await supervisor.revertForGuest(machine, to: target) { _ in }
        #expect(try await notice(machine)?.sequence == 3)
        #expect(try await notice(machine)?.revert?.by == .guest)
    }

    @Test func memoryThatDoesNotLoadSetsBootedAndTheReason() async throws {
        let machine = try await running()
        let memory = try await supervisor.takeSnapshot(
            of: machine, origin: .guest(account: "root"), named: "m1", includingMemory: true)
        let revert = Task { try await supervisor.revert("dev", to: memory.id.uuidString) }
        try await eventually { control.powerOffCount > 0 }
        world.launcher.exit(7)
        _ = try await revert.value
        #expect(try await notice(machine)?.revert?.booted == false)

        _ = try await supervisor.checkIn(machine.id, worker: FakeWorkerLauncher.firstWorker + 1, control: control)
        try await supervisor.report(.stopped, detail: nil, restoreFailure: "the host's build changed", for: machine.id)

        try await eventually { try await notice(machine)?.revert?.booted == true }
        #expect(try await notice(machine)?.revert?.reason == "the host's build changed")
    }

    @Test func aRestartAnswersStopsThenStarts() async throws {
        let machine = try await running()
        let answered = Locked(false)
        let restart = Task { try await supervisor.restartForGuest(machine) { answered.withLock { $0 = true } } }
        try await eventually { control.stopCount > 0 }
        #expect(answered.value)
        #expect(await supervisor.isRestartingForGuest(machine.id))
        #expect(try await notice(machine)?.restart != nil)

        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        world.launcher.exit(7)

        let status = try #require(try await restart.value)
        #expect(status.state == .starting)
        #expect(world.launcher.launched.count == 2)
        #expect(await supervisor.isRestartingForGuest(machine.id) == false)
    }

    @Test func aRestartKeepsTheRunsWindowAndNetworkChoice() async throws {
        let machine = try await world.machine()
        _ = try await supervisor.startMachine(
            named: "dev", options: StartOptions(opensWindow: false, withoutNetwork: true))
        _ = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        let restart = Task { try await supervisor.restartForGuest(machine) {} }
        try await eventually { control.stopCount > 0 }

        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        world.launcher.exit(7)
        _ = try #require(try await restart.value)

        let assignment = try await supervisor.checkIn(
            machine.id, worker: FakeWorkerLauncher.firstWorker + 1, control: control)
        #expect(machine.network != nil)
        #expect(!assignment.opensWindow)
        #expect(assignment.spec.network == nil)
    }

    @Test func aMacOSRestartKeepsItsPlaceBetweenTheStopAndTheStart() async throws {
        let world = UpdateWorld()
        func macOS(_ name: String) async throws -> MachineConfiguration {
            var machine = MachineConfiguration(
                name: name, operatingSystem: .macOS, cpuCount: 2, memorySize: 4 << 30, diskSize: 64 << 30,
                network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
                display: DisplaySpec(width: 1920, height: 1200, scale: 2), account: GuestAccount(user: "ana"))
            machine.lastBuild = FakeInstalledApp.a
            try await world.store.update(machine)
            return machine
        }
        let (mac1, mac2, _) = (try await macOS("mac1"), try await macOS("mac2"), try await macOS("mac3"))
        let control = try await world.run(mac1, worker: 7)
        _ = try await world.run(mac2, worker: 8)
        let restart = Task { try await world.supervisor.restartForGuest(mac1) {} }
        try await world.eventually { control.stopCount > 0 }
        try await world.supervisor.report(.stopped, detail: nil, for: mac1.id)

        let refusal = await #expect(throws: ServiceError.self) {
            try await world.supervisor.startMachine(named: "mac3", options: StartOptions())
        }
        guard case .macOSMachineLimit = refusal else {
            Issue.record("mac3 started in mac1's place: \(String(describing: refusal))")
            return
        }

        world.launcher.exit(7)
        #expect(try await restart.value?.state == .starting)
    }

    // Another request on the machine while the restart waits for its worker to end, which then starts nothing.
    func restartCancelled(by request: @escaping @Sendable (VirtualMachineSupervisor, VirtualMachineID) async -> Void)
        async throws -> VirtualMachineStatus?
    {
        let machine = try await running()
        _ = try await supervisor.createSnapshot(of: "dev", named: "p1", includingMemory: false)
        let restart = Task { try await supervisor.restartForGuest(machine) {} }
        try await eventually { control.stopCount > 0 }
        let other = Task { [supervisor] in await request(supervisor, machine.id) }
        try await eventually { await supervisor.isRestartingForGuest(machine.id) == false }
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        world.launcher.exit(7)
        let status = try await restart.value
        await other.value
        return status
    }

    @Test func aStopDuringTheRestartCancelsTheStart() async throws {
        let status = try await restartCancelled { supervisor, id in
            _ = try? await supervisor.stop(id, force: true, workspace: .take, discardingMemory: false)
        }
        #expect(status == nil)
        #expect(world.launcher.launched.count == 1)
    }

    @Test func aStartDuringTheRestartCancelsItsStart() async throws {
        let status = try await restartCancelled { supervisor, _ in
            _ = try? await supervisor.startMachine(named: "dev")
        }
        #expect(status == nil)
        #expect(world.launcher.launched.count == 1)
    }

    @Test func aSuspendDuringTheRestartCancelsTheStart() async throws {
        let status = try await restartCancelled { supervisor, _ in
            _ = try? await supervisor.suspendMachine(named: "dev")
        }
        #expect(status == nil)
        #expect(world.launcher.launched.count == 1)
    }

    @Test func aDeleteDuringTheRestartCancelsTheStart() async throws {
        let status = try await restartCancelled { supervisor, _ in
            _ = try? await supervisor.deleteMachine(named: "dev")
        }
        #expect(status == nil)
        #expect(world.launcher.launched.count == 1)
    }

    // The revert stops the machine that was shutting down, as on any such machine, and leaves it stopped.
    @Test func aRevertDuringTheRestartCancelsTheStart() async throws {
        let status = try await restartCancelled { supervisor, _ in
            _ = try? await supervisor.revert("dev", to: "p1")
        }
        #expect(status == nil)
        #expect(world.launcher.launched.count == 1)
        #expect(try await world.library.machine(named: "dev").guestNotice?.revert?.name == "p1")
    }

    @Test func aStartTheLaunchGateRefusesLeavesTheMachineStopped() async throws {
        let draining = UpdateGate()
        let world = AgentWorld(gate: draining)
        let machine = try await world.machine()
        try await world.run(machine)
        let restart = Task { try await world.supervisor.restartForGuest(machine) {} }
        try await eventually { world.control.stopCount > 0 }
        draining.startDraining()

        try await world.supervisor.report(.stopped, detail: nil, for: machine.id)
        world.launcher.exit(7)

        await #expect(throws: ServiceError.self) { _ = try await restart.value }
        #expect(world.launcher.launched.count == 1)
        #expect(try await world.supervisor.virtualMachines().first?.state == .stopped)
    }

    @Test func theWorkersNoticeNamesTheSnapshotOnlyWithTheGrant() async throws {
        let machine = try await world.machine()
        _ = try await supervisor.createSnapshot(of: "dev", named: "p1", includingMemory: false)
        _ = try await supervisor.revert("dev", to: "p1")
        _ = try await supervisor.startMachine(named: "dev")

        let stripped = try #require(try await supervisor.checkIn(machine.id, worker: 7, control: control).guestNotice)
        _ = try await world.person.grant(
            GrantRequest(client: GuestClient.name, target: .machine("dev"), scopes: [.snapshots], duration: .always))
        let named = try await supervisor.checkIn(machine.id, worker: 7, control: control).guestNotice

        #expect(stripped.sequence == 1)
        let revert = try #require(stripped.revert)
        #expect(revert.snapshot == nil && revert.name == nil && revert.takenAt == nil && revert.by == nil)
        #expect(revert.booted)
        #expect(named?.revert?.name == "p1" && named?.revert?.by == .person)
    }

    @Test func aTemporaryMachinesWorkerGetsTheNoticeStripped() async throws {
        var machine = try await world.machine()
        machine.isEphemeral = true
        try await world.store.update(machine)
        let revert = GuestNotice.Revert(
            snapshot: UUID(), name: "secret", takenAt: .now, includesMemory: false, at: .now, by: .person, booted: true)
        _ = try await world.library.changeGuestNotice(of: machine.id) { $0.reverted(revert) }
        _ = try await supervisor.startMachine(named: "dev")

        let notice = try await supervisor.checkIn(machine.id, worker: 7, control: control).guestNotice

        #expect(notice?.sequence == 1)
        #expect(notice?.revert?.name == nil && notice?.revert?.snapshot == nil)
    }

    func followed(_ program: String, on machine: MachineConfiguration) async throws -> FollowedProcess {
        try await supervisor.startFollowing(GuestProcessRequest([program]), in: machine.id, machine: machine.name)
    }

    // How long a guest's revert or restart would wait for the programs followed from the Mac (ADR-0131 point 10).
    func waitForFollowed(_ machine: MachineConfiguration, upTo wait: Duration) async -> Duration {
        let started = ContinuousClock.now
        await supervisor.waitForFollowedPrograms(of: machine.id, upTo: wait)
        return ContinuousClock.now - started
    }

    @Test func programsWhoseExitWasReadOrThatWereReleasedAreNotWaitedFor() async throws {
        let machine = try await running()
        control.guest.endless = ["build", "server"]
        let build = try await followed("build", on: machine)
        let server = try await followed("server", on: machine)
        #expect(await waitForFollowed(machine, upTo: .milliseconds(300)) >= .milliseconds(300))

        let completing = Task { try await build.complete(input: nil, outputLimit: 1024) }
        control.guest.end(control.guest.startedProcesses[0], exitCode: 0)
        #expect(try await completing.value.exitCode == 0)
        try await server.signal(.kill)
        try await server.release()

        #expect(await waitForFollowed(machine, upTo: .seconds(5)) < .milliseconds(500))
    }

    // The worker answers `guestProcessLost` for a program its agent no longer holds, and the follower gives up there.
    @Test func aProgramTheAgentNoLongerHoldsIsNotWaitedFor() async throws {
        let machine = try await running()
        control.guest.endless = ["server"]
        let server = try await followed("server", on: machine)
        #expect(await waitForFollowed(machine, upTo: .milliseconds(300)) >= .milliseconds(300))

        let reason = "The guest agent connected again at 10:00:00: it restarted."
        control.lostReason = reason
        await #expect(throws: ServiceError.guestProcessLost(reason)) { _ = try await server.wait(upTo: .zero) }

        #expect(await waitForFollowed(machine, upTo: .seconds(5)) < .milliseconds(500))
    }

    @Test func aMachineStartedAgainForgetsTheProgramsFollowedBefore() async throws {
        let machine = try await running()
        control.guest.endless = ["server"]
        _ = try await followed("server", on: machine)
        #expect(await waitForFollowed(machine, upTo: .milliseconds(300)) >= .milliseconds(300))

        let stop = Task { [supervisor] in
            _ = try? await supervisor.stop(machine.id, force: true, workspace: .take, discardingMemory: false)
        }
        try await eventually { control.powerOffCount > 0 }
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        world.launcher.exit(7)
        await stop.value
        try await world.run(machine, worker: FakeWorkerLauncher.firstWorker + 1)

        #expect(await waitForFollowed(machine, upTo: .seconds(5)) < .milliseconds(500))
    }

    @Test func aCloneHasNoGuestNotice() async throws {
        let machine = try await world.machine()
        _ = try await world.library.changeGuestNotice(of: machine.id) { $0.restarted(at: .now) }
        let clone = try await supervisor.cloneMachine(CloneRequest(source: "dev", name: "copy"))
        #expect(clone.guestNotice == nil)
        #expect(try await notice(machine)?.sequence == 1)
    }
}
