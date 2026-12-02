import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// A suspended library machine is listed from its bundle, so it outlives osmatesd and the Mac's restart; a start resumes
// it, a stop refuses it unless its memory is discarded, and what would no longer meet its memory is refused (ADR-0064).
extension VirtualMachineSupervisorTests {
    static let suspension = Suspension(
        savedAt: Date(timeIntervalSince1970: 1_790_000_100), hostBuild: "26A434", bytes: 3 << 30, flushed: true,
        networkPath: .direct, discController: false)

    func suspended(_ supervisor: VirtualMachineSupervisor, name: String = "dev") async throws
        -> MachineConfiguration
    {
        let machine = try await createMachine(name, in: supervisor)
        await store.suspend(machine.id, Self.suspension)
        return machine
    }

    @Test func suspendsThroughItsWorker() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)

        let suspend = Task { try await supervisor.suspendMachine(named: "dev") }
        try await eventually { control.suspendCount == 1 }
        await store.suspend(machine.id, Self.suspension)
        try await supervisor.report(
            WorkerReport(.suspended, worker: 7, suspension: Self.suspension), for: machine.id)
        let status = try await suspend.value

        #expect(status.state == .suspended && status.suspension == Self.suspension)
        #expect(control.stopCount == 0 && launcher.terminated.isEmpty)
    }

    // ADR-0111: the listing carries the worker's answer until the machine ends or a new worker checks in.
    @Test func recordsWhetherTheWorkerCanSuspend() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)
        #expect(try await supervisor.info(of: "dev").status.canSuspend == false)

        try await supervisor.record(.suspendable(true), for: machine.id)

        #expect(try await supervisor.info(of: "dev").status.canSuspend)
        #expect(try await supervisor.library().machines.first?.status.canSuspend == true)
        let events = try await supervisor.events(after: nil, of: "dev", waiting: .zero)
        #expect(events.last?.kind == .suspendable(true))
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        #expect(try await supervisor.library().machines.first?.status.canSuspend == false)

        _ = try await supervisor.startMachine(named: "dev")
        try await supervisor.record(.suspendable(true), for: machine.id)
        #expect(try await supervisor.library().machines.first?.status.canSuspend == true)
        _ = try await supervisor.checkIn(machine.id, worker: 8, control: control)
        #expect(try await supervisor.library().machines.first?.status.canSuspend == false, "a new worker tells anew")
    }

    @Test func refusesToSuspendWithoutRoomForTheMemory() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 1 << 30, free: 1 << 40))

        await #expect(throws: ServiceError.self) { try await supervisor.suspendMachine(named: "dev") }
        #expect(control.suspendCount == 0)
    }

    @Test func neverSuspendsAnEphemeralMachine() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        let clone = try await supervisor.clone(CloneRequest(source: "dev", name: "sandbox", isEphemeral: true))
        _ = try await runMachine(clone, in: supervisor)

        do {
            _ = try await supervisor.suspendMachine(named: "sandbox")
            Issue.record("a temporary machine suspended")
        } catch ServiceError.cannotSuspend(let name, _) {
            #expect(name == "sandbox")
        }
        #expect(control.suspendCount == 0)
    }

    @Test func listsSuspendedMachinesAfterARestart() async throws {
        _ = try await suspended(makeSupervisor())
        let restarted = makeSupervisor()

        let status = try #require(try await restarted.virtualMachines().first)
        let info = try await restarted.info(of: "dev")

        #expect(status.state == .suspended && status.suspension == Self.suspension)
        #expect(info.status.state == .suspended && info.status.suspension == Self.suspension)
        let listed = try #require(try await restarted.library().machines.first?.status)
        #expect(
            listed.state == .suspended && listed.suspension == Self.suspension, "the library window's and vm list's")
    }

    @Test func resumesASuspendedMachineOnStartWithoutRewritingItsSeed() async throws {
        let supervisor = makeSupervisor()
        let machine = try await suspended(supervisor)

        _ = try await supervisor.startMachine(named: "dev")
        let assignment = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)

        #expect(assignment.spec.savedState == .suspension)
        #expect(assignment.spec.suspension == store.bundle(for: machine.id).suspension.url)
        #expect(await store.rewrittenSeeds[machine.id] == nil)
        let status = try #require(try await supervisor.virtualMachines().first)
        #expect(status.detail?.hasPrefix("Resumed from memory saved") == true)
    }

    @Test func resumesWithoutTheNetworkItWasSavedWithout() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        var suspension = Self.suspension
        suspension.withoutNetwork = true
        await store.suspend(machine.id, suspension)

        _ = try await supervisor.startMachine(named: "dev")
        let assignment = try await supervisor.checkIn(machine.id, worker: 7, control: control)

        #expect(assignment.spec.network == nil && assignment.spec.savedState == .suspension)
    }

    @Test func startsASuspendedMachineWithoutItsNetworkOnlyAsSaved() async throws {
        let supervisor = makeSupervisor()
        _ = try await suspended(supervisor)

        await #expect(throws: ServiceError.self) {
            try await supervisor.startMachine(named: "dev", options: StartOptions(withoutNetwork: true))
        }
        #expect(launcher.launched.isEmpty)
    }

    @Test func stopRefusesASuspendedMachineWithoutDiscard() async throws {
        let supervisor = makeSupervisor()
        let machine = try await suspended(supervisor)

        await #expect(throws: ServiceError.machineSuspended("dev")) { try await supervisor.stop(machine.id) }
        #expect(await store.suspensions[machine.id] == Self.suspension)
        #expect(
            ServiceError.machineSuspended("dev").explanation.actions == [
                .start(machine: "dev", withoutNetwork: false, queue: false), .startFromDisk(machine: "dev"),
            ])
    }

    @Test func stopDiscardsASuspensionWhenAsked() async throws {
        let supervisor = makeSupervisor()
        let machine = try await suspended(supervisor)

        _ = try await supervisor.stop(machine.id, force: false, workspace: .take, discardingMemory: true)

        #expect(await store.discardedSuspensions == [machine.id])
        #expect(try await supervisor.virtualMachines().first?.state == .stopped)
        let events = try await supervisor.events(after: nil, of: "dev", waiting: .zero).map(\.kind)
        #expect(events.contains(.suspensionDiscarded))
    }

    @Test func revertDiscardsTheSuspension() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        await store.suspend(machine.id, Self.suspension)

        let result = try await supervisor.revert("dev", to: "clean")

        #expect(result.status.state == .stopped)
        #expect(await store.suspensions[machine.id] == nil)
        #expect(try await supervisor.virtualMachines().first?.state == .stopped)
        let events = try await supervisor.events(after: nil, of: "dev", waiting: .zero).map(\.kind)
        #expect(events.contains(.suspensionDiscarded))
    }

    // Its memory is lost to the revert, so a policy that keeps memory saves it from the suspension first.
    @Test func revertSavesASuspendedMachineWithItsMemoryFirst() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        _ = try await supervisor.change(
            .snapshotPolicy(SnapshotPolicyEdit(beforeReverting: true, schedule: .never, includesMemory: true, keep: 3)),
            of: "dev")
        await store.suspend(machine.id, Self.suspension)

        let result = try await supervisor.revert("dev", to: "clean")

        let saved = try #require(result.savedBefore)
        #expect(saved.includesMemory)
        #expect(await store.snapshotsOfSuspensions.contains(saved.id))
    }

    @Test func revertsASuspendedMachineToAMemorySnapshot() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)
        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "warm", includingMemory: true)
        try await supervisor.report(.suspended, detail: nil, for: machine.id)
        await store.suspend(machine.id, Self.suspension)

        _ = try await supervisor.revert("dev", to: "warm")
        let assignment = try await supervisor.checkIn(machine.id, worker: 8, control: control)

        #expect(await store.suspensions[machine.id] == nil)
        #expect(
            assignment.spec.savedState == .snapshot(store.bundle(for: machine.id).snapshot(snapshot.id).savedState.url))
    }

    @Test func snapshotsASuspendedMachineWithItsMemory() async throws {
        let supervisor = makeSupervisor()
        let machine = try await suspended(supervisor)

        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "saved", includingMemory: true)

        #expect(snapshot.includesMemory && snapshot.hostBuild == Self.suspension.hostBuild)
        #expect(await store.snapshotsOfSuspensions == [snapshot.id])
        #expect(await store.suspensions[machine.id] == Self.suspension, "the machine stays suspended")
    }

    @Test func aSuspendedMachinesDiskSnapshotIsWholeOnlyIfItsDisksWereFlushed() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        var unflushed = Self.suspension
        unflushed.flushed = false
        await store.suspend(machine.id, unflushed)

        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "disk", includingMemory: false)

        #expect(!snapshot.includesMemory && snapshot.isCrashConsistent)
    }

    @Test func clonesASuspendedMachineFromItsDisks() async throws {
        let supervisor = makeSupervisor()
        _ = try await suspended(supervisor)

        let clone = try await supervisor.clone(CloneRequest(source: "dev", name: "copy"))

        #expect(await store.suspensions[clone.id] == nil)
        #expect(try await supervisor.info(of: "copy").status.state == .stopped)
    }

    @Test func refusesGuestRequestsWhileSuspended() async throws {
        let supervisor = makeSupervisor()
        let machine = try await suspended(supervisor)

        await #expect(throws: ServiceError.machineSuspended("dev")) {
            try await supervisor.guest(.info, in: machine.id)
        }
        await #expect(throws: ServiceError.machineSuspended("dev")) { try await supervisor.screenshot(of: machine.id) }
    }

    @Test func refusesHardwareAndDisplayChangesWhileSuspended() async throws {
        let supervisor = makeSupervisor()
        let machine = try await supervisor.createMachine(
            MachineRequest(
                name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
                display: DisplaySpec(width: 1600, height: 900)))
        await store.suspend(machine.id, Self.suspension)

        await #expect(throws: ServiceError.machineSuspended("dev")) {
            _ = try await supervisor.change(.cpuCount(1), of: "dev")
        }
        await #expect(throws: ServiceError.machineSuspended("dev")) {
            _ = try await supervisor.resizeDisplay(of: "dev", width: 1280, height: 800, scale: nil)
        }
    }

    // A resume whose memory did not load leaves the machine suspended, never booted under its memory.
    @Test func aSuspensionThatDoesNotLoadStaysSuspended() async throws {
        let supervisor = makeSupervisor()
        let machine = try await suspended(supervisor)
        _ = try await supervisor.startMachine(named: "dev")
        _ = try await supervisor.checkIn(machine.id, worker: 7, control: control)

        try await supervisor.report(
            WorkerReport(
                .suspended, detail: "The saved memory did not load: the processor differs.", worker: 7,
                suspension: Self.suspension),
            for: machine.id)
        launcher.exit(7)

        let status = try #require(try await supervisor.virtualMachines().first)
        #expect(status.state == .suspended && status.detail?.contains("processor differs") == true)
        #expect(launcher.launched == [machine.id], "no boot from the disk")
    }

    // A record a later build no longer decodes still holds the machine's memory: listed suspended with why, never
    // resumed or booted, and discarded by a stop that asks.
    @Test func listsASuspensionItCannotReadAsSuspended() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        await store.suspendUnreadably(machine.id, because: "suspension.json has no key withoutNetwork")

        let status = try #require(try await supervisor.virtualMachines().first)

        #expect(status.state == .suspended && status.suspension == nil)
        #expect(status.detail?.contains("has no key withoutNetwork") == true, "\(status.detail ?? "")")
        #expect(status.detail?.contains("Start it from its disk") == true, "\(status.detail ?? "")")
    }

    @Test func refusesToStartOverASuspensionItCannotRead() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        await store.suspendUnreadably(machine.id, because: "suspension.json has no key withoutNetwork")

        do {
            _ = try await supervisor.startMachine(named: "dev")
            Issue.record("a machine started over a suspension it cannot read")
        } catch ServiceError.suspensionUnreadable(let name, _) {
            #expect(name == "dev")
        }
        #expect(launcher.launched.isEmpty)
        await #expect(throws: ServiceError.self) { try await supervisor.stop(machine.id) }
    }

    @Test func stopDiscardsASuspensionItCannotRead() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        await store.suspendUnreadably(machine.id, because: "suspension.json has no key withoutNetwork")

        _ = try await supervisor.stop(machine.id, force: false, workspace: .take, discardingMemory: true)

        #expect(await store.discardedSuspensions == [machine.id])
        #expect(try await supervisor.virtualMachines().first?.state == .stopped)
    }

    // A machine from a spec file is suspended in its spec's place, which osmatesd knows from its record.
    @Test func stopDiscardsTheSuspensionOfAMachineFromASpecFile() async throws {
        let suspensions = FakeSuspensionStore()
        let supervisor = makeSupervisor(suspensions: suspensions)
        let place = SuspensionFiles(url: URL(filePath: "/specs/alpine-suspended", directoryHint: .isDirectory))
        var spec = Fixtures.spec()
        spec.suspension = place.url
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)
        suspensions.place(place, holds: Self.suspension)
        try await supervisor.report(WorkerReport(.suspended, worker: 4242, suspension: Self.suspension), for: spec.id)

        await #expect(throws: ServiceError.machineSuspended("alpine")) { try await supervisor.stop(spec.id) }
        _ = try await supervisor.stop(spec.id, force: false, workspace: .take, discardingMemory: true)

        #expect(suspensions.discards == [place.url] && suspensions.suspensions.isEmpty)
        let status = try #require(try await supervisor.virtualMachines().first { $0.id == spec.id })
        #expect(status.state == .stopped && status.suspension == nil)
        let events = try await supervisor.events(after: nil, of: "alpine", waiting: .zero).map(\.kind)
        #expect(events.contains(.suspensionDiscarded))
    }

    @Test func aStopDuringASuspendGoesToTheWorker() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)
        try await supervisor.report(.stopping, detail: "Saving the machine's memory to suspend it.", for: machine.id)

        try await supervisor.stop(machine.id)

        #expect(control.stopCount == 1, "the worker waits for its save")
    }
}
