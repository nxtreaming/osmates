import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0152 decision 4: osmatesd decides at a cold start whether a Linux run on Virtualization.framework has the xHCI
// controller for discs, and saved memory restores with the controller its run had, whatever the drive holds now.
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineSupervisorDiscControllerTests {
    static let disc = URL(filePath: "/Users/dat/Downloads/osmdisc1.iso")
    let world = UpdateWorld()

    func headless(_ name: String = "dev") async throws -> MachineConfiguration {
        let machine = try await world.supervisor.createMachine(
            MachineRequest(name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        _ = try await world.supervisor.change(.snapshotPolicy(SnapshotPolicyEdit(.none)), of: name)
        return machine
    }

    func checkIn(
        _ machine: MachineConfiguration, worker: Int32 = 7, control: FakeMachineControl = FakeMachineControl()
    ) async throws -> MachineAssignment {
        let assignment = try await world.supervisor.checkIn(machine.id, worker: worker, control: control)
        try await world.supervisor.report(.running, detail: nil, for: machine.id)
        return assignment
    }

    @Test func aColdStartWithoutADiscHasNoController() async throws {
        let dev = try await headless()

        _ = try await world.supervisor.startMachine(named: "dev")
        let assignment = try await checkIn(dev)

        #expect(assignment.spec.discController == false && !assignment.spec.takesDiscsWhileRunning)
    }

    @Test func aColdStartWithADiscHasTheController() async throws {
        let dev = try await headless()
        _ = try await world.supervisor.change(.disc(.insert(Self.disc, drive: 1, force: false)), of: "dev")

        _ = try await world.supervisor.startMachine(named: "dev")
        let assignment = try await checkIn(dev)

        #expect(assignment.spec.discController == true && assignment.spec.takesDiscsWhileRunning)
    }

    // The disc is recorded now, but the memory was saved by a run without the controller, which a restore must match.
    @Test func aResumeHasTheControllerItsRunHad() async throws {
        let without = try await headless("without")
        _ = try await world.supervisor.change(.disc(.insert(Self.disc, drive: 1, force: false)), of: "without")
        var saved = UpdateWorld.suspension
        saved.discController = false
        await world.store.suspend(without.id, saved)
        let with = try await headless("with")
        saved.discController = true
        await world.store.suspend(with.id, saved)

        _ = try await world.supervisor.startMachine(named: "without")
        let resumedWithout = try await checkIn(without, worker: 7)
        _ = try await world.supervisor.startMachine(named: "with")
        let resumedWith = try await checkIn(with, worker: 8)

        #expect(resumedWithout.spec.savedState == .suspension && resumedWithout.spec.discController == false)
        #expect(resumedWith.spec.savedState == .suspension && resumedWith.spec.discController == true)
    }

    @Test func aMemorySnapshotRecordsTheRunsControllerAndItsRevertTakesIt() async throws {
        let dev = try await headless()
        _ = try await world.supervisor.change(.disc(.insert(Self.disc, drive: 1, force: false)), of: "dev")
        _ = try await world.supervisor.startMachine(named: "dev")
        let control = FakeMachineControl()
        control.discDrivesAnswer = [DiscDrive(disc: Self.disc)]
        _ = try await checkIn(dev, control: control)

        let memory = try await world.supervisor.createSnapshot(of: "dev", named: "memory", includingMemory: true)
        let disk = try await world.supervisor.createSnapshot(of: "dev", named: "disk", includingMemory: false)
        #expect(memory.discController == true && memory.disc == Self.disc)
        #expect(disk.discController == nil)

        try await world.supervisor.report(.stopped, detail: nil, for: dev.id)
        _ = try await world.supervisor.change(.disc(.eject(drive: 1, force: false)), of: "dev")
        _ = try await world.supervisor.revert("dev", to: "memory")
        let reverted = try await checkIn(dev, worker: 8)

        #expect(reverted.spec.savedState != nil && reverted.spec.discController == true)
        #expect(reverted.spec.discDrives == [DiscDrive(disc: Self.disc)], "the revert puts the snapshot's disc back")
    }

    // Memory saved without the record says nothing of the controller, which a restore does not guess.
    @Test func aResumeWithoutTheRecordIsRefused() async throws {
        let dev = try await headless()
        var saved = UpdateWorld.suspension
        saved.discController = nil
        await world.store.suspend(dev.id, saved)

        await #expect(
            throws: ServiceError.suspensionUnreadable(
                "dev", reason: "it does not say whether its run had a USB controller for discs")
        ) {
            _ = try await world.supervisor.startMachine(named: "dev")
        }
    }

    @Test func aRevertOfMemoryWithoutTheRecordStartsFromTheDisk() async throws {
        let dev = try await headless()
        _ = try await world.supervisor.startMachine(named: "dev")
        _ = try await checkIn(dev)
        var memory = try await world.supervisor.createSnapshot(of: "dev", named: "memory", includingMemory: true)
        try await world.supervisor.report(.stopped, detail: nil, for: dev.id)
        memory.discController = nil
        try await world.store.updateSnapshot(memory, of: dev.id)

        _ = try await world.supervisor.revert("dev", to: "memory")
        let reverted = try await checkIn(dev, worker: 8)

        #expect(reverted.spec.savedState == nil, "booted from its disk")
    }
}
