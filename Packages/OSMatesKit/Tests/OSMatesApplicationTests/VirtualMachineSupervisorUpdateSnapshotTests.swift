import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// ADR-0094: a library machine's first start on another version of OSMates saves it first. This osmatesd runs A
// (0.2.0); B (0.2.99) is the version that ran the machine before it.
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineSupervisorUpdateSnapshotTests {
    let world = UpdateWorld()
    let a = FakeInstalledApp.a
    let b = FakeInstalledApp.b

    @discardableResult
    func lastRan(
        _ machine: MachineConfiguration, on build: AppBuild?,
        _ change: (inout MachineConfiguration) -> Void = { _ in }
    ) async throws -> MachineConfiguration {
        var current = try await world.library.machine(named: machine.name)
        current.lastBuild = build
        change(&current)
        try await world.store.update(current)
        return current
    }

    func updates(of machine: MachineConfiguration) async throws -> [SnapshotRecord] {
        try await world.library.snapshots(of: machine).filter { $0.origin.kind == .beforeUpdate }
    }

    func lastBuild(of name: String) async throws -> AppBuild? {
        try await world.library.machine(named: name).lastBuild
    }

    func start(_ name: String = "dev", _ options: StartOptions = StartOptions()) async throws {
        _ = try await world.supervisor.startMachine(named: name, options: options)
    }

    // Checked in and running, with the detail its worker reports.
    func runs(_ machine: MachineConfiguration, worker: Int32 = 7, detail: String? = nil) async throws -> String? {
        _ = try await world.supervisor.checkIn(machine.id, worker: worker, control: FakeMachineControl())
        try await world.supervisor.report(.running, detail: detail, for: machine.id)
        return try await world.supervisor.info(of: machine.name).status.detail
    }

    func events(of name: String = "dev") async throws -> [VirtualMachineEvent.Kind] {
        try await world.supervisor.events(after: nil, of: name, waiting: .zero).map(\.kind)
    }

    func mark(_ machine: MachineConfiguration) async throws {
        try await world.store.setAfterUpdate(
            AfterUpdate(action: .resume, version: "0.2.99", signature: "bbbb2222", opensWindow: false), of: machine.id)
    }

    @Test func savesAStoppedMachineBeforeItsFirstStartOnAnotherVersion() async throws {
        let machine = try await world.createMachine()
        try await lastRan(machine, on: b)

        try await start()

        let saved = try await updates(of: machine)
        #expect(saved.count == 1)
        let snapshot = try #require(saved.first)
        #expect(snapshot.origin == .beforeUpdate(from: b, to: a) && snapshot.name == "Before OSMates 0.2.0")
        guard case .beforeUpdate(let from, let to) = snapshot.origin else { return }
        #expect(from.isIdentical(to: b) && to.isIdentical(to: a))
        #expect(!snapshot.includesMemory && !snapshot.isCrashConsistent)
        let events = try await events()
        let taken = try #require(events.firstIndex(of: .snapshotsChanged))
        let starting = try #require(events.firstIndex(of: .state(.starting, detail: nil)))
        #expect(taken < starting, "the snapshot comes before the launch: \(events)")
        #expect(world.launcher.launched == [machine.id])
        #expect(try await lastBuild(of: "dev")?.isIdentical(to: a) == true)
        let detail = try await runs(machine, detail: "Debian booted.")
        #expect(detail == "Saved as snapshot \"Before OSMates 0.2.0\" first. Debian booted.")
    }

    // As a bundle made before the record: its start records the build, and the next version saves it.
    @Test func aMachineWithoutABuildTakesNoSnapshotAndRecordsOne() async throws {
        let machine = try await world.createMachine()
        try await lastRan(machine, on: nil)

        try await start()

        #expect(try await updates(of: machine).isEmpty)
        #expect(try await lastBuild(of: "dev")?.isIdentical(to: a) == true)
        _ = try await runs(machine)
        try await world.supervisor.report(.stopped, detail: nil, for: machine.id)
        try await lastRan(machine, on: b)
        try await start()
        #expect(try await updates(of: machine).count == 1)
    }

    // Whatever the policy's switches say (ADR-0079 point 3, as ADR-0094 amends it).
    @Test func savesAMachineWhosePolicyTakesNoAutomaticSnapshots() async throws {
        let machine = try await world.createMachine()
        try await lastRan(machine, on: b) { $0.snapshotPolicy = .none }

        try await start()

        #expect(try await updates(of: machine).count == 1)
    }

    @Test func takesNoSnapshotOnARebuildOfTheSameVersion() async throws {
        let machine = try await world.createMachine()
        try await lastRan(machine, on: AppBuild(version: "0.2.0", signature: "cccc3333", engine: "e1"))

        try await start()

        #expect(try await updates(of: machine).isEmpty)
        #expect(try await lastBuild(of: "dev")?.isIdentical(to: a) == true)
    }

    @Test func takesNoSecondSnapshotAtTheNextStart() async throws {
        let machine = try await world.createMachine()
        try await lastRan(machine, on: b)
        try await start()
        _ = try await runs(machine)
        try await world.supervisor.report(.stopped, detail: nil, for: machine.id)

        try await start()

        #expect(try await updates(of: machine).count == 1)
        #expect(world.launcher.launched == [machine.id, machine.id])
        #expect(try await runs(machine, worker: 8) == nil)
    }

    // The disks as the suspend left them, flushed; memory too only when the policy saves memory, cloned from the
    // suspension the start resumes.
    @Test(arguments: [false, true]) func savesASuspendedMachinesDisksBeforeItResumes(policySavesMemory: Bool)
        async throws
    {
        let machine = try await world.createMachine()
        try await lastRan(machine, on: b) { $0.snapshotPolicy.includesMemory = policySavesMemory }
        let suspension = Suspension(
            savedAt: Date(timeIntervalSince1970: 1_790_000_100), hostBuild: "26A434", bytes: 3 << 30, flushed: true,
            guestTools: false, networkPath: .direct, discController: false)
        await world.store.suspend(machine.id, suspension)

        try await start()

        let snapshot = try #require(try await updates(of: machine).first)
        #expect(snapshot.includesMemory == policySavesMemory && !snapshot.isCrashConsistent)
        #expect(await world.store.snapshotsOfSuspensions.contains(snapshot.id) == policySavesMemory)
        if policySavesMemory {
            #expect(snapshot.hostBuild == "26A434" && snapshot.guestTools == false)
        }
        let assignment = try await world.supervisor.checkIn(machine.id, worker: 7, control: FakeMachineControl())
        #expect(assignment.spec.savedState == .suspension)
        #expect(await world.store.discardedSuspensions.isEmpty)
    }

    // ADR-0093 point 10's boot from the disk still says what was saved first.
    @Test func memoryTheUpdateSavedThatDoesNotLoadStillSaysTheSnapshot() async throws {
        let machine = try await world.createMachine()
        try await lastRan(machine, on: b)
        try await mark(machine)
        await world.store.suspend(machine.id, UpdateWorld.suspension)

        try await start()

        let snapshot = try #require(try await updates(of: machine).first)
        #expect(!snapshot.includesMemory)
        #expect(world.launcher.launched == [machine.id])
        _ = try await world.supervisor.checkIn(machine.id, worker: 7, control: FakeMachineControl())
        try await world.supervisor.report(
            WorkerReport(
                .suspended, detail: "The saved memory did not load.", worker: 7,
                restoreFailure: "Virtualization.framework refused it: invalid argument",
                suspension: UpdateWorld.suspension),
            for: machine.id)
        try await eventually(timeout: .seconds(20)) { world.launcher.launched.count == 2 }
        let detail = try #require(try await runs(machine, worker: 8))
        #expect(detail.hasPrefix("Saved as snapshot \"Before OSMates 0.2.0\" first. "), "\(detail)")
        #expect(detail.contains("does not load in OSMates 0.2.0"), "\(detail)")
        #expect(try await updates(of: machine).count == 1)
    }

    // A record this build cannot read says nothing of a flush, so the disks are saved as after a power cut.
    @Test func savesTheDisksOfAnUnreadableSuspensionAsAfterAPowerCut() async throws {
        let machine = try await world.createMachine()
        try await lastRan(machine, on: b) { $0.snapshotPolicy.includesMemory = true }
        try await mark(machine)
        await world.store.suspendUnreadably(machine.id, because: "keyNotFound(withoutNetwork)")

        try await start()

        let snapshot = try #require(try await updates(of: machine).first)
        #expect(!snapshot.includesMemory && snapshot.isCrashConsistent)
        #expect(await world.store.discardedSuspensions == [machine.id])
        let assignment = try await world.supervisor.checkIn(machine.id, worker: 7, control: FakeMachineControl())
        #expect(assignment.spec.savedState == nil)
        try await world.supervisor.report(.running, detail: nil, for: machine.id)
        let detail = try #require(try await world.supervisor.info(of: "dev").status.detail)
        #expect(
            detail.hasPrefix(
                "Saved as snapshot \"Before OSMates 0.2.0\" first. Its memory, saved by OSMates 0.2.99 for the update, "
                    + "cannot be read by OSMates 0.2.0"), "\(detail)")
    }

    // A revert takes no turn: one that ends while the start's snapshot is taken leaves no memory to resume, and the
    // start boots the disk the revert put back.
    @Test func aRevertThatEndsDuringTheSnapshotLeavesTheStartToBootItsDisk() async throws {
        let machine = try await world.createMachine()
        _ = try await world.supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        try await lastRan(machine, on: b) { $0.snapshotPolicy = .none }
        await world.store.suspend(machine.id, UpdateWorld.suspension)
        await world.store.holdStaging()
        let supervisor = world.supervisor
        let starting = Task { try await supervisor.startMachine(named: "dev", options: StartOptions()) }
        try await eventually(timeout: .seconds(20)) { await world.store.heldStagingCount == 1 }

        _ = try await world.supervisor.revert("dev", to: "clean")
        await world.store.releaseStaging()
        _ = try await starting.value

        #expect(try await updates(of: machine).count == 1)
        #expect(world.launcher.launched == [machine.id])
        let assignment = try await world.supervisor.checkIn(machine.id, worker: 7, control: FakeMachineControl())
        #expect(assignment.spec.savedState == nil)
    }

    @Test func refusesBadInputBeforeAnySnapshot() async throws {
        let machine = try await world.createMachine()
        try await lastRan(machine, on: b)
        await world.store.suspend(machine.id, UpdateWorld.suspension)
        let other = try await world.createMachine("web")
        try await lastRan(other, on: b)
        await world.store.suspendUnreadably(other.id, because: "dataCorrupted")

        await #expect(throws: ServiceError.self) { try await start("dev", StartOptions(withoutNetwork: true)) }
        do {
            try await start("web")
            Issue.record("web started")
        } catch ServiceError.suspensionUnreadable(let name, _) {
            #expect(name == "web")
        }

        for refused in [machine, other] {
            #expect(try await updates(of: refused).isEmpty)
            #expect(try await lastBuild(of: refused.name)?.isIdentical(to: b) == true)
        }
        #expect(world.launcher.launched.isEmpty)
    }

    @Test func refusesTheStartWhenTheSnapshotFails() async throws {
        let machine = try await world.createMachine()
        try await lastRan(machine, on: b)
        await world.store.failSnapshotStaging(with: ServiceError.storageFailed("the clone of disk.img failed"))

        do {
            try await start()
            Issue.record("dev started")
        } catch ServiceError.snapshotFailed(let reason) {
            #expect(reason.hasPrefix("dev did not start: OSMates 0.2.0 saves a machine"), "\(reason)")
            #expect(reason.contains("the clone of disk.img failed"), "\(reason)")
        }

        #expect(world.launcher.launched.isEmpty)
        #expect(try await updates(of: machine).isEmpty)
        #expect(try await lastBuild(of: "dev")?.isIdentical(to: b) == true)
        let failed = try await events().compactMap { kind -> String? in
            if case .automaticSnapshotFailed(let reason) = kind { reason } else { nil }
        }
        #expect(failed.count == 1 && failed.first?.contains("the clone of disk.img failed") == true, "\(failed)")
    }

    @Test func leavesTemporaryMachinesAlone() async throws {
        let machine = try await world.createMachine()
        try await lastRan(machine, on: b) {
            $0.isEphemeral = true
            $0.snapshotPolicy = .none
        }

        try await start()

        #expect(try await world.library.snapshots(of: machine).isEmpty)
        #expect(try await lastBuild(of: "dev")?.isIdentical(to: b) == true)
        #expect(world.launcher.launched == [machine.id])
    }

    @Test func savesACloneOfAMachineAnotherVersionRan() async throws {
        let source = try await world.createMachine()
        try await lastRan(source, on: b)
        _ = try await world.supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        let ofState = try await world.supervisor.clone(CloneRequest(source: "dev", name: "copy"))
        let ofSnapshot = try await world.supervisor.clone(
            CloneRequest(source: "dev", snapshot: "clean", name: "fresh"))

        try await start("copy")
        try await start("fresh")

        let saved = try #require(try await updates(of: ofState).first)
        #expect(saved.origin == .beforeUpdate(from: b, to: a))
        #expect(try await updates(of: ofSnapshot).isEmpty)
    }

    // It boots the state the target snapshot keeps, and the revert records the build.
    @Test func aRevertThatBootsTakesNoUpdateSnapshot() async throws {
        let machine = try await world.createMachine()
        await world.store.suspend(machine.id, UpdateWorld.suspension)
        _ = try await world.supervisor.createSnapshot(of: "dev", named: "warm", includingMemory: true)
        try await lastRan(machine, on: b)

        _ = try await world.supervisor.revert("dev", to: "warm")

        #expect(world.launcher.launched == [machine.id])
        #expect(try await updates(of: machine).isEmpty)
        #expect(try await lastBuild(of: "dev")?.isIdentical(to: a) == true)
        _ = try await runs(machine)
        try await world.supervisor.report(.stopped, detail: nil, for: machine.id)
        try await start()
        #expect(try await updates(of: machine).isEmpty)
    }

    @Test func prunesTheOldestBeforeUpdateSnapshotBeyondKeep() async throws {
        let machine = try await world.createMachine()
        let earlier = ["0.1.0", "0.1.1", "0.1.2"].map { AppBuild(version: $0, signature: "dddd\($0)") }

        for (index, build) in earlier.enumerated() {
            try await lastRan(machine, on: build) { $0.snapshotPolicy.keep = 2 }
            try await start()
            _ = try await runs(machine, worker: 7 + Int32(index))
            try await world.supervisor.report(.stopped, detail: nil, for: machine.id)
        }

        let kept = try await updates(of: machine).map { snapshot -> String? in
            if case .beforeUpdate(let from, _) = snapshot.origin { from.version } else { nil }
        }
        #expect(kept == ["0.1.1", "0.1.2"])
    }

    @Test func refusesAMachineInAWorkerOfAnotherBuildBeforeAnySnapshot() async throws {
        let machine = try await world.createMachine()
        try await lastRan(machine, on: b)
        world.bundleLock.setHolder(
            WorkerLock(pid: 900, build: "0.2.99 (bbbb2222)"), at: world.library.machineLock(of: machine.id))

        do {
            try await start()
            Issue.record("dev started")
        } catch ServiceError.machineInUse(let name, _) {
            #expect(name == "dev")
        }

        #expect(try await world.library.snapshots(of: machine).isEmpty)
        #expect(try await lastBuild(of: "dev")?.isIdentical(to: b) == true)
    }
}
