import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

// Snapshots keep the screen and the hardware, reverts save the machine first, turn it off and bring a memory snapshot's
// hardware back, and hardware and the network change only while the machine is stopped (ADR-0079, ADR-0064).
extension VirtualMachineSupervisorTests {
    static let screen = Data("the screen".utf8)

    func withDisplay(_ machine: MachineConfiguration) async throws -> MachineConfiguration {
        var machine = try await library.machine(named: machine.name)
        machine.display = DisplaySpec(width: 1280, height: 800)
        try await store.update(machine)
        return machine
    }

    func reverting(_ supervisor: VirtualMachineSupervisor, _ name: String, to snapshot: String, worker: Int32 = 7)
        async throws -> RevertResult
    {
        let revert = Task { try await supervisor.revert(name, to: snapshot) }
        // The worker exits once it has turned the machine off, or been asked to shut down one that was shutting down.
        while control.powerOffCount == 0, control.stopCount == 0 { await Task.yield() }
        launcher.exit(worker)
        return try await revert.value
    }

    // MARK: - Screens

    @Test func keepsTheScreenWithARunningMachinesSnapshot() async throws {
        let supervisor = makeSupervisor()
        let machine = try await withDisplay(try await createMachine(in: supervisor))
        _ = try await runMachine(machine, in: supervisor)

        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "warm", includingMemory: false)

        #expect(control.screenshotSizes.last == .some(nil), "at the display's size")
        #expect(try await supervisor.snapshotScreen(snapshot.id.uuidString, of: "dev") == FakeMachineControl.png)
        #expect(try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).first?.hasScreen == true)
    }

    @Test func aFailedScreenshotStillTakesTheSnapshot() async throws {
        let supervisor = makeSupervisor()
        let machine = try await withDisplay(try await createMachine(in: supervisor))
        _ = try await runMachine(machine, in: supervisor)
        control.failScreenshots(with: TestFailure())

        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "warm", includingMemory: false)

        #expect(try await supervisor.snapshotScreen(snapshot.id.uuidString, of: "dev") == nil)
        #expect(try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).map(\.id) == [snapshot.id])
    }

    @Test func clonesTheLastScreenForAStoppedMachine() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        try await store.saveThumbnail(Self.screen, for: machine.id)

        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "cold", includingMemory: false)

        #expect(try await supervisor.snapshotScreen(snapshot.id.uuidString, of: "dev") == Self.screen)
    }

    @Test func aMachineWithoutDisplayHasNoScreen() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)

        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "headless", includingMemory: false)

        #expect(control.screenshots == 0)
        #expect(try await supervisor.snapshotScreen(snapshot.id.uuidString, of: "dev") == nil)
    }

    // MARK: - Hardware

    @Test func recordsTheHardwareInEverySnapshot() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)

        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)

        #expect(snapshot.hardware == machine.hardware)
        #expect(snapshot.origin == .manual && !snapshot.isKept)
    }

    @Test func memoryRevertPutsTheSnapshotsHardwareBack() async throws {
        let supervisor = makeSupervisor()
        let machine = try await withDisplay(try await createMachine(in: supervisor))
        _ = try await runMachine(machine, in: supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "warm", includingMemory: true)
        launcher.exit(7)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        _ = try await supervisor.change(.memorySize(3 << 30), of: "dev")
        _ = try await supervisor.change(.cpuCount(3), of: "dev")
        try await library.setDisplay(
            DisplaySpec(width: 1920, height: 1080), of: try await library.machine(named: "dev"))

        _ = try await supervisor.revert("dev", to: "warm")

        let reverted = try await library.machine(named: "dev")
        #expect(reverted.cpuCount == 2 && reverted.memorySize == 2 << 30)
        #expect(reverted.display == DisplaySpec(width: 1280, height: 800))
    }

    // A change recorded while the machine ran is not the hardware its memory was saved with.
    @Test func aRunningMachinesSnapshotHasItsRunsHardware() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)
        var changed = try await library.machine(named: "dev")
        changed.cpuCount = 4
        changed.memorySize = 4 << 30
        try await store.update(changed)

        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "warm", includingMemory: true)

        #expect(snapshot.hardware.cpuCount == 2 && snapshot.hardware.memorySize == 2 << 30)
    }

    @Test func diskOnlyRevertKeepsTheCurrentHardware() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        _ = try await supervisor.change(.memorySize(3 << 30), of: "dev")

        _ = try await supervisor.revert("dev", to: "clean")

        #expect(try await library.machine(named: "dev").memorySize == 3 << 30)
    }

    @Test func revertTakesTheRestoredDisksSize() async throws {
        let supervisor = makeSupervisor()
        var machine = try await createMachine(in: supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "small", includingMemory: false)
        machine = try await library.machine(named: "dev")
        machine.diskSize = 16 << 30
        try await store.update(machine)

        _ = try await supervisor.revert("dev", to: "small")

        #expect(try await library.machine(named: "dev").diskSize == 8 << 30)
    }

    // MARK: - Before a revert

    @Test func takesASnapshotBeforeReverting() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        let target = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)

        let result = try await supervisor.revert("dev", to: "clean")

        let saved = try #require(result.savedBefore)
        #expect(saved.name == "Before reverting to clean")
        #expect(saved.origin == .beforeRevert(target: "clean", undoing: nil))
        #expect(await store.reverts.map(\.snapshot) == [target.id])
        #expect(
            try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).map(\.id) == [
                target.id, saved.id,
            ])
    }

    @Test func aFailedSnapshotBeforeRevertingStopsTheRevert() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        control.snapshotRefusal = .snapshotFailed("the guest did not flush")

        await #expect(throws: ServiceError.self) { try await supervisor.revert("dev", to: "clean") }

        #expect(await store.reverts.isEmpty)
        #expect(control.stopCount == 0 && control.powerOffCount == 0, "the machine still runs")
    }

    // Its state is discarded, so neither the guest's shutdown nor a last thumbnail is waited for, once the snapshot
    // before it is saved (ADR-0064 point 20).
    @Test func revertTurnsTheRunningMachineOffWithoutAskingItsGuest() async throws {
        let supervisor = makeSupervisor()
        let machine = try await withDisplay(try await createMachine(in: supervisor))
        _ = try await runMachine(machine, in: supervisor)
        let target = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        let taken = control.snapshots.count
        let snapshotsAtPowerOff = Mutex<Int?>(nil)
        control.onPowerOff = { [control] in snapshotsAtPowerOff.withLock { $0 = control.snapshots.count } }

        let result = try await reverting(supervisor, "dev", to: "clean")

        #expect(snapshotsAtPowerOff.withLock { $0 } == taken + 1, "the policy's snapshot first")
        #expect(result.savedBefore?.origin == .beforeRevert(target: "clean", undoing: nil))
        #expect(control.powerOffCount == 1 && control.stopCount == 0, "the guest is not asked")
        #expect(control.screenshotSizes == [nil, nil], "the snapshots' screens, no thumbnail")
        #expect(await store.reverts.map(\.snapshot) == [target.id])
        #expect(result.status.state == .starting && launcher.launched == [machine.id, machine.id])
    }

    enum NothingSavedFirst: CaseIterable, Sendable {
        case policyOff
        case ephemeral
    }

    // A machine whose revert saves nothing first, as its policy or its being temporary has it.
    func machineSavingNothingBeforeARevert(_ reason: NothingSavedFirst, in supervisor: VirtualMachineSupervisor)
        async throws -> MachineConfiguration
    {
        let machine = try await createMachine(in: supervisor)
        switch reason {
        case .policyOff:
            var policy = SnapshotPolicy.standard
            policy.beforeReverting = false
            _ = try await supervisor.change(.snapshotPolicy(SnapshotPolicyEdit(policy)), of: machine.name)
            return machine
        case .ephemeral:
            _ = try await supervisor.createSnapshot(of: machine.name, named: "base", includingMemory: false)
            return try await supervisor.cloneMachine(
                CloneRequest(source: machine.name, snapshot: "base", name: "scratch", isEphemeral: true))
        }
    }

    @Test(arguments: NothingSavedFirst.allCases)
    func revertsWithNothingSavedFirstByTurningItOffAtOnce(_ reason: NothingSavedFirst) async throws {
        let supervisor = makeSupervisor()
        let machine = try await machineSavingNothingBeforeARevert(reason, in: supervisor)
        _ = try await runMachine(machine, in: supervisor)
        let target = try await supervisor.createSnapshot(of: machine.name, named: "clean", includingMemory: false)
        let taken = control.snapshots.count

        let result = try await reverting(supervisor, machine.name, to: "clean")

        #expect(result.savedBefore == nil && result.notSavedBecause != nil && control.snapshots.count == taken)
        #expect(control.powerOffCount == 1 && control.stopCount == 0)
        #expect(await store.reverts.map(\.snapshot) == [target.id])
        #expect(result.status.state == .starting)
    }

    // A worker that has not checked in, as one whose start outlasted its wait, has no session to ask: it is force-quit,
    // never quit as the Dock does (ADR-0064 point 20).
    @Test func revertsAMachineWhoseWorkerHasNotCheckedInByForceQuittingIt() async throws {
        let supervisor = makeSupervisor()
        let machine = try await machineSavingNothingBeforeARevert(.policyOff, in: supervisor)
        let target = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        _ = try await supervisor.startMachine(named: "dev")
        try await supervisor.report(.running, detail: nil, for: machine.id)

        let result = try await supervisor.revert("dev", to: "clean")

        let worker = FakeWorkerLauncher.firstWorker
        #expect(launcher.forceTerminated == [worker] && launcher.terminated.isEmpty)
        #expect(control.powerOffCount == 0 && control.stopCount == 0)
        #expect(await store.reverts.map(\.snapshot) == [target.id])
        #expect(result.status.state == .starting && launcher.launched == [machine.id, machine.id])
        let events = try await supervisor.events(after: nil, of: "dev", waiting: .zero).map(\.kind)
        #expect(events.contains(.state(.stopped, detail: "osmatesd force-quit the worker, which had not checked in.")))
    }

    enum LeftStopped: CaseIterable, Sendable {
        case filesFailed
        case noRoomToStart
        case wasShuttingDown

        var error: ServiceError? {
            switch self {
            case .filesFailed: .storageFailed(TestFailure().description)
            case .noRoomToStart: VirtualMachineSupervisorTests.refusal(.start)
            case .wasShuttingDown: nil
            }
        }
    }

    // Its stop was left for the revert to start it again; once the revert does not, it goes as at any stop (ADR-0033,
    // ADR-0064 point 20).
    @Test(arguments: LeftStopped.allCases)
    func deletesAnEphemeralMachineARevertLeavesStopped(_ reason: LeftStopped) async throws {
        let supervisor = makeSupervisor()
        let machine = try await machineSavingNothingBeforeARevert(.ephemeral, in: supervisor)
        _ = try await runMachine(machine, in: supervisor)
        _ = try await supervisor.createSnapshot(of: machine.name, named: "clean", includingMemory: false)
        switch reason {
        case .filesFailed: await store.failReverts(with: TestFailure())
        case .noRoomToStart: await store.setVolume(Self.short)
        case .wasShuttingDown: try await supervisor.report(.stopping, detail: nil, for: machine.id)
        }

        if let error = reason.error {
            await #expect(throws: error) { try await reverting(supervisor, machine.name, to: "clean") }
        } else {
            #expect(try await reverting(supervisor, machine.name, to: "clean").status.state == .stopped)
        }

        #expect(launcher.launched == [machine.id], "not started again")
        #expect(try await supervisor.virtualMachines().map(\.name) == ["dev"])
        let events = try await supervisor.events(after: nil, of: machine.name, waiting: .zero).map(\.kind)
        #expect(events.last == .deleted)
    }

    // Only a revert that leaves it stopped deletes it; one never started is still there to start.
    @Test func keepsAStoppedEphemeralMachineItReverts() async throws {
        let supervisor = makeSupervisor()
        let machine = try await machineSavingNothingBeforeARevert(.ephemeral, in: supervisor)
        _ = try await supervisor.createSnapshot(of: machine.name, named: "clean", includingMemory: false)

        let result = try await supervisor.revert(machine.name, to: "clean")

        #expect(result.status.state == .stopped)
        #expect(Set(try await supervisor.virtualMachines().map(\.name)) == ["dev", "scratch"])
    }

    @Test func revertsAStartingMachineOnceItRuns() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        let target = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        _ = try await supervisor.startMachine(named: "dev")

        let revert = Task { try await supervisor.revert("dev", to: "clean") }
        try await Task.sleep(for: .milliseconds(100))
        _ = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        while control.powerOffCount == 0 { await Task.yield() }
        launcher.exit(7)
        let result = try await revert.value

        #expect(result.savedBefore?.includesMemory == false && control.snapshots.count == 1, "of the running machine")
        #expect(await store.reverts.map(\.snapshot) == [target.id])
        #expect(result.status.state == .starting, "it ran, so it starts again")
    }

    // Its disk is saved once its shutdown has ended, never cut short, and it stays stopped.
    @Test func stopsAMachineThatShutsDownBeforeSavingIt() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)
        let target = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        let taken = control.snapshots.count
        try await supervisor.report(.stopping, detail: nil, for: machine.id)

        let result = try await reverting(supervisor, "dev", to: "clean")

        #expect(result.savedBefore?.includesMemory == false && control.snapshots.count == taken, "from its files")
        #expect(control.powerOffCount == 0, "its shutdown is waited for")
        #expect(result.status.state == .stopped)
        #expect(await store.reverts.map(\.snapshot) == [target.id])
        #expect(launcher.launched == [machine.id])
    }

    @Test func revertsAPausedMachineWhenTheSnapshotBeforeIsRefused() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)
        let target = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        let full = PauseReason.volumeFull(path: "/Volumes/Data/disk.img")
        try await supervisor.report(.paused, detail: full.description, pauseReason: full, for: machine.id)

        let result = try await reverting(supervisor, "dev", to: "clean")

        #expect(result.savedBefore == nil && result.notSavedBecause?.contains("full") == true)
        #expect(control.powerOffCount == 1 && control.stopCount == 0, "turned off, not asked")
        #expect(await store.reverts.map(\.snapshot) == [target.id])
        let events = try await supervisor.events(after: nil, of: "dev", waiting: .zero).map(\.kind)
        #expect(events.contains { if case .automaticSnapshotFailed = $0 { true } else { false } })
    }

    @Test func revertTurnsOffAMachineThePersonPausedOnceItIsSaved() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)
        let target = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        try await supervisor.pause(machine.id)
        try await supervisor.report(
            .paused, detail: PauseReason.person.description, pauseReason: .person, for: machine.id)
        let taken = control.snapshots.count
        let snapshotsAtPowerOff = Mutex<Int?>(nil)
        control.onPowerOff = { [control] in snapshotsAtPowerOff.withLock { $0 = control.snapshots.count } }

        let result = try await reverting(supervisor, "dev", to: "clean")

        #expect(result.savedBefore?.origin == .beforeRevert(target: "clean", undoing: nil))
        #expect(snapshotsAtPowerOff.withLock { $0 } == taken + 1, "the policy's snapshot first")
        #expect(control.powerOffCount == 1 && control.stopCount == 0, "turned off, not asked")
        #expect(await store.reverts.map(\.snapshot) == [target.id])
        #expect(result.status.state == .starting)
    }

    // Undo Agent Session saves the machine through the same path.
    @Test func savesTheDisksBeforeRevertingWhenTheMachineRefusesItsMemory() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)
        let target = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        var policy = SnapshotPolicy.standard
        policy.includesMemory = true
        _ = try await supervisor.change(.snapshotPolicy(SnapshotPolicyEdit(policy)), of: "dev")
        let reason = "\(SavedMemoryRefusal.controllersWithoutDriver(["0000:00:0c.0"]))"
        control.memorySnapshotRefusal = .memoryNotSaved("dev", reason: reason)

        let result = try await reverting(supervisor, "dev", to: "clean")

        let saved = try #require(result.savedBefore)
        #expect(!saved.includesMemory && saved.origin == .beforeRevert(target: "clean", undoing: nil))
        #expect(result.notSavedBecause == "dev's memory was not saved first, because \(reason).")
        #expect(await store.reverts.map(\.snapshot) == [target.id])
        #expect(
            try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).map(\.id) == [
                target.id, saved.id,
            ])
        let events = try await supervisor.events(after: nil, of: "dev", waiting: .zero).map(\.kind)
        #expect(events.contains(.automaticSnapshotWithoutMemory(reason: reason)))
    }

    // A change sets only its fields on the policy osmatesd has, so two clients' changes of different fields both stay
    // (A-R01).
    @Test func aPolicyChangeSetsOnlyItsFields() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)

        _ = try await supervisor.change(.snapshotPolicy(SnapshotPolicyEdit(schedule: .daily)), of: "dev")
        let info = try await supervisor.change(.snapshotPolicy(SnapshotPolicyEdit(keep: 2)), of: "dev")

        let policy = SnapshotPolicy(beforeReverting: true, schedule: .daily, includesMemory: false, keep: 2)
        #expect(info.configuration?.snapshotPolicy == policy)
        #expect(try await library.machine(named: "dev").snapshotPolicy == policy)
        await #expect(throws: ServiceError.self) {
            _ = try await supervisor.change(.snapshotPolicy(SnapshotPolicyEdit(keep: 0)), of: "dev")
        }
        #expect(try await library.machine(named: "dev").snapshotPolicy == policy)
    }

    @Test func noSnapshotBeforeRevertingWhenThePolicySaysNo() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        var policy = SnapshotPolicy.standard
        policy.beforeReverting = false
        _ = try await supervisor.change(.snapshotPolicy(SnapshotPolicyEdit(policy)), of: "dev")

        let result = try await supervisor.revert("dev", to: "clean")

        #expect(result.savedBefore == nil && result.notSavedBecause != nil)
        #expect(try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).count == 1)
    }

    @Test func ephemeralMachinesTakeNoAutomaticSnapshots() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        let clone = try await supervisor.cloneMachine(
            CloneRequest(source: "dev", snapshot: "clean", name: "scratch", isEphemeral: true))
        #expect(clone.snapshotPolicy == .none)
        _ = try await supervisor.createSnapshot(of: "scratch", named: "a", includingMemory: false)

        let result = try await supervisor.revert("scratch", to: "a")

        #expect(result.savedBefore == nil)
    }

    // Undo Agent Session reverts through the same path, so the machine as the agent left it is saved first.
    @Test func undoingASessionSavesTheMachineFirst() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        let mark = AgentSessionMark(
            clientKey: "k", clientName: "claude-code",
            session: .process(MachineOwner(processIdentifier: 4242, startedAt: .now)), startedAt: .now)
        let session = try await supervisor.takeSnapshot(
            of: machine, origin: .agentSession(mark), includingMemory: false)

        _ = try await supervisor.undoAgentSession(of: "dev", expecting: session.id)

        let saved = try #require(
            try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).map(\.record).last)
        #expect(saved.name == "Before undoing claude-code session")
        #expect(saved.origin == .beforeRevert(target: session.name, undoing: "claude-code"))
    }

    // A memory snapshot of a run without the network or a window, whose memory then does not load: osmatesd starts the
    // disk with the configuration's network and the run's window (ADR-0078, ADR-0079 point 2).
    @Test func bootsTheDiskWithItsNetworkWhenSavedMemoryDoesNotLoad() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await supervisor.startMachine(
            named: "dev", options: StartOptions(opensWindow: false, withoutNetwork: true))
        _ = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        let warm = try await supervisor.createSnapshot(of: "dev", named: "warm", includingMemory: true)
        #expect(warm.withoutNetwork)
        _ = try await reverting(supervisor, "dev", to: "warm")
        let restore = try await supervisor.checkIn(machine.id, worker: 8, control: control)
        #expect(restore.spec.savedState != nil && restore.spec.network == nil)
        #expect(!restore.opensWindow)

        try await supervisor.report(
            .stopped, detail: "The saved memory did not load: it differs", restoreFailure: "it differs",
            for: machine.id)
        while launcher.launched.count < 3 { await Task.yield() }
        let boot = try await supervisor.checkIn(machine.id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)

        #expect(boot.spec.savedState == nil && boot.spec.network == machine.network)
        #expect(!boot.opensWindow)
        let status = try await supervisor.info(of: "dev").status
        #expect(status.state == .running && status.detail?.contains("from its disk") == true)
    }

    // A revert that starts a running machine again keeps the window its run had, from memory or the disk (ADR-0079
    // point 2).
    @Test(arguments: [false, true], [false, true])
    func aRevertStartsTheMachineAgainWithItsRunsWindow(opensWindow: Bool, includingMemory: Bool) async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await supervisor.startMachine(named: "dev", options: StartOptions(opensWindow: opensWindow))
        _ = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: includingMemory)

        let result = try await reverting(supervisor, "dev", to: "clean")

        #expect(result.status.state == .starting)
        let again = try await supervisor.checkIn(machine.id, worker: 8, control: control)
        #expect(again.opensWindow == opensWindow)
        #expect((again.spec.savedState != nil) == includingMemory && again.spec.network == machine.network)
    }

    // A run without its network device starts again without it from the disk; the configuration keeps the network
    // (ADR-0078 point 7).
    @Test func aDiskRevertStartsARunWithoutItsNetworkWithoutIt() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await supervisor.startMachine(named: "dev", options: StartOptions(withoutNetwork: true))
        _ = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)

        _ = try await reverting(supervisor, "dev", to: "clean")

        let again = try await supervisor.checkIn(machine.id, worker: 8, control: control)
        #expect(machine.network != nil && again.spec.network == nil && again.opensWindow)
        #expect(try await library.machine(named: "dev").network == machine.network)
    }

    // A machine that was not running has no run to follow: memory starts it with its window.
    @Test func aMemoryRevertOfAStoppedMachineOpensItsWindow() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await supervisor.startMachine(named: "dev", options: StartOptions(opensWindow: false))
        _ = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        _ = try await supervisor.createSnapshot(of: "dev", named: "warm", includingMemory: true)
        launcher.exit(7)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)

        _ = try await supervisor.revert("dev", to: "warm")

        #expect(try await supervisor.checkIn(machine.id, worker: 8, control: control).opensWindow)
    }

    // A restarted osmatesd takes the run's window from the worker's rejoin, so that a revert keeps it.
    @Test func aRevertAfterARejoinKeepsTheRunsWindow() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        let spec = try await library.startSpec(for: machine)
        _ = try await supervisor.rejoin(
            MachineAssignment(spec: spec, opensWindow: false), state: .running, worker: 7, control: control)
        #expect(await supervisor.startOptions(of: machine)?.opensWindow == false)
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)

        _ = try await reverting(supervisor, "dev", to: "clean")

        #expect(try await !supervisor.checkIn(machine.id, worker: 8, control: control).opensWindow)
    }

    // The person's Keep holds a session's snapshot beside the last 3 (ADR-0077 point 10).
    @Test func keptSessionSnapshotsOutliveTheLastThree() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        for minute in 0..<5 {
            let start = Date(timeIntervalSince1970: TimeInterval(1_000 + minute * 60))
            let mark = AgentSessionMark(
                clientKey: "k", clientName: "claude-code",
                session: .process(MachineOwner(processIdentifier: Int32(100 + minute), startedAt: start)),
                startedAt: start,
                endedAt: start + 30)
            try await store.commitSnapshot(
                SnapshotRecord(
                    name: "s\(minute)", createdAt: start, includesMemory: false, origin: .agentSession(mark),
                    hardware: machine.hardware, isKept: minute == 0),
                screen: nil, of: machine.id)
        }

        await library.trimSessionSnapshots(of: machine)

        #expect(
            try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).map(\.record.name) == [
                "s0", "s2", "s3", "s4",
            ])
    }

    // MARK: - Settings

    @Test func changesProcessorsAndMemoryOfAStoppedMachine() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)

        _ = try await supervisor.change(.cpuCount(4), of: "dev")
        let info = try await supervisor.change(.memorySize(6 << 30), of: "dev")

        #expect(info.configuration?.cpuCount == 4 && info.configuration?.memorySize == 6 << 30)
        #expect(control.appliedChanges.isEmpty)
    }

    @Test func refusesHardwareChangesWhileRunning() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)

        await #expect(throws: ServiceError.settingNeedsStoppedMachine("dev")) {
            _ = try await supervisor.change(.cpuCount(4), of: "dev")
        }
        await #expect(throws: ServiceError.settingNeedsStoppedMachine("dev")) {
            _ = try await supervisor.change(.network(.shared(name: "lab")), of: "dev")
        }
        #expect(try await library.machine(named: "dev").cpuCount == 2)
    }

    @Test func refusesValuesOutsideTheLimits() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)

        await #expect(throws: ServiceError.self) { _ = try await supervisor.change(.cpuCount(11), of: "dev") }
        await #expect(throws: ServiceError.self) { _ = try await supervisor.change(.memorySize(64 << 30), of: "dev") }
        #expect(try await supervisor.resourceLimits(of: "dev").cpuCounts == 1...10)
    }

    // A network a spec file's machine made with other settings would refuse the machine at its next start.
    @Test func refusesJoiningANetworkMadeWithOtherSettings() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        _ = try await networks.acquire(NetworkSpec(name: "lab", mode: .hostOnly))

        await #expect(
            throws: ServiceError.networkNameTaken(NetworkSpec(name: "lab", mode: .hostOnly), machines: [])
        ) {
            _ = try await supervisor.change(.network(.shared(name: "lab")), of: "dev")
        }
        #expect(NetworkChoice(try await library.machine(named: "dev").network) == .nat)
        _ = try await supervisor.change(.network(.shared(name: "other")), of: "dev")
    }

    // A revert writes a memory snapshot's hardware.
    @Test func refusesHardwareChangesWhileReverting() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        await store.holdReverts()
        let revert = Task { try await supervisor.revert("dev", to: "clean") }
        while await store.heldRevertCount == 0 { await Task.yield() }

        await #expect(throws: ServiceError.machineBeingReverted("dev")) {
            _ = try await supervisor.change(.cpuCount(4), of: "dev")
        }

        await store.releaseReverts()
        _ = try await revert.value
    }

    @Test func changesTheNetworkOfAStoppedMachine() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)

        let info = try await supervisor.change(.network(.shared(name: "lab")), of: "dev")

        #expect(NetworkChoice(info.configuration?.network) == .shared(name: "lab"))
        #expect(info.configuration?.network?.macAddress == machine.network?.macAddress)
    }

    @Test func changesThePolicyOfARunningMachine() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)
        var policy = SnapshotPolicy.standard
        policy.schedule = .hourly

        let info = try await supervisor.change(.snapshotPolicy(SnapshotPolicyEdit(policy)), of: "dev")

        #expect(info.configuration?.snapshotPolicy.schedule == .hourly)
        #expect(control.appliedChanges.isEmpty, "only recorded")
    }

    @Test func switchesAShareToReadOnlyLive() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        _ = try await supervisor.change(.share(Self.work), of: machine.name)
        try await run(machine, in: supervisor)
        var readOnly = Self.work
        readOnly.readOnly = true

        _ = try await supervisor.change(.share(readOnly), of: machine.name)

        #expect(control.appliedChanges == [.share(readOnly)])
        #expect(try await library.machine(named: machine.name).shares == [readOnly])
    }

    @Test func emitsSettingsChanged() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)

        _ = try await supervisor.change(.cpuCount(3), of: "dev")

        let events = try await supervisor.events(after: nil, of: "dev", waiting: .zero).map(\.kind)
        #expect(events.filter { $0 == .settingsChanged }.count == 1)
    }

    @Test func startChecksTheLimits() async throws {
        let supervisor = makeSupervisor()
        var machine = try await createMachine(in: supervisor)
        machine.cpuCount = 64
        try await store.update(machine)

        await #expect(throws: ServiceError.self) { _ = try await supervisor.startMachine(named: "dev") }
        await #expect(throws: ServiceError.self) {
            _ = try await supervisor.cloneMachine(CloneRequest(source: "dev", name: "copy"))
        }
        #expect(launcher.launched.isEmpty)
    }

    // MARK: - Names

    @Test func renamesAndKeepsASnapshot() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)

        let renamed = try await supervisor.editSnapshot("clean", of: "dev", SnapshotEdit(name: "fresh", isKept: true))

        #expect(renamed.name == "fresh" && renamed.isKept)
        #expect(try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).map(\.record) == [renamed])
        let events = try await supervisor.events(after: nil, of: "dev", waiting: .zero).map(\.kind)
        #expect(events.last == .snapshotsChanged)
    }

    @Test func refusesARenameToANameInUse() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "a", includingMemory: false)
        _ = try await supervisor.createSnapshot(of: "dev", named: "b", includingMemory: false)

        await #expect(throws: ServiceError.snapshotNameInUse("a")) {
            _ = try await supervisor.editSnapshot("b", of: "dev", SnapshotEdit(name: "a"))
        }
        await #expect(throws: ServiceError.snapshotNameInUse("b")) {
            _ = try await supervisor.createSnapshot(of: "dev", named: "b", includingMemory: false)
        }
    }

    @Test func refusesASharedSnapshotName() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        let first = try await supervisor.takeSnapshot(of: machine, origin: .schedule(.hourly), includingMemory: false)
        let second = try await supervisor.takeSnapshot(of: machine, origin: .schedule(.hourly), includingMemory: false)

        await #expect(throws: ServiceError.ambiguousSnapshot("Hourly snapshot", [first.id, second.id])) {
            _ = try await supervisor.revert("dev", to: "Hourly snapshot")
        }
        _ = try await supervisor.revert("dev", to: second.id.uuidString)
    }

    // MARK: - Retention

    @Test func prunesAfterAnAutomaticSnapshot() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        var policy = SnapshotPolicy.standard
        policy.keep = 2
        _ = try await supervisor.change(.snapshotPolicy(SnapshotPolicyEdit(policy)), of: "dev")
        _ = try await supervisor.createSnapshot(of: "dev", named: "manual", includingMemory: false)

        var taken: [SnapshotRecord] = []
        for _ in 0..<4 {
            taken.append(
                try await supervisor.takeSnapshot(of: machine, origin: .schedule(.daily), includingMemory: false))
        }

        let names = try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).map(\.record.id)
        #expect(names.count == 3 && names.contains(taken[2].id) && names.contains(taken[3].id))
    }

    @Test func prunesWhenKeepIsLowered() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        for _ in 0..<4 {
            _ = try await supervisor.takeSnapshot(of: machine, origin: .schedule(.hourly), includingMemory: false)
        }
        var policy = SnapshotPolicy.standard
        policy.keep = 1

        _ = try await supervisor.change(.snapshotPolicy(SnapshotPolicyEdit(policy)), of: "dev")

        #expect(try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).count == 1)
    }

    // Reverting to the snapshot the last revert saved, with keep 1: the new one does not prune the target.
    @Test func retentionLeavesTheSnapshotARevertGoesTo() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        var policy = SnapshotPolicy.standard
        policy.keep = 1
        _ = try await supervisor.change(.snapshotPolicy(SnapshotPolicyEdit(policy)), of: "dev")
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        let first = try #require(try await supervisor.revert("dev", to: "clean").savedBefore)

        let second = try await supervisor.revert("dev", to: first.id.uuidString)

        #expect(await store.reverts.last?.snapshot == first.id)
        let ids = try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).map(\.id)
        #expect(ids.contains(first.id) && second.savedBefore.map { ids.contains($0.id) } == true)
    }

    @Test func aRevertsTargetIsNotDeletedUntilItEnds() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        await store.holdReverts()
        let revert = Task { try await supervisor.revert("dev", to: "clean") }
        while await store.heldRevertCount == 0 { await Task.yield() }

        await #expect(throws: ServiceError.machineBeingReverted("dev")) {
            try await supervisor.deleteSnapshot("clean", of: "dev")
        }

        await store.releaseReverts()
        _ = try await revert.value
        try await supervisor.deleteSnapshot("clean", of: "dev")
    }

    // A deletion that fails leaves the new snapshot taken, with an event.
    @Test func aSnapshotStaysTakenWhenRetentionFails() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        var policy = SnapshotPolicy.standard
        policy.keep = 1
        _ = try await supervisor.change(.snapshotPolicy(SnapshotPolicyEdit(policy)), of: "dev")
        _ = try await supervisor.takeSnapshot(of: machine, origin: .schedule(.hourly), includingMemory: false)
        await store.failSnapshotDeletes(with: TestFailure())

        let second = try await supervisor.takeSnapshot(of: machine, origin: .schedule(.hourly), includingMemory: false)

        #expect(
            try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).map(\.id).contains(second.id))
        let events = try await supervisor.events(after: nil, of: "dev", waiting: .zero).map(\.kind)
        #expect(events.contains { if case .retentionFailed = $0 { true } else { false } })
    }

    @Test func clonesKeepThePolicy() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        var policy = SnapshotPolicy.standard
        policy.schedule = .daily
        _ = try await supervisor.change(.snapshotPolicy(SnapshotPolicyEdit(policy)), of: "dev")

        let clone = try await supervisor.cloneMachine(CloneRequest(source: "dev", name: "copy"))

        #expect(clone.snapshotPolicy == policy)
    }
}
