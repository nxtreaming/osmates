import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0093 point 14: a machine in a worker of another build stays that worker's; osmatesd lists it, refuses what would
// meet it, and ends it only through `end`.
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineSupervisorForeignTests {
    let world = UpdateWorld()

    func announced(_ name: String = "dev", state: VirtualMachineState = .running) async throws
        -> (MachineConfiguration, FakeForeignControl)
    {
        let machine = try await world.createMachine(name)
        let control = FakeForeignControl()
        world.bundleLock.setHolder(
            WorkerLock(pid: 900, build: "0.1.0 (cccc3333)", machine: machine.id, name: name),
            at: world.library.machineLock(of: machine.id))
        await world.supervisor.announce(HostUpdateTests.foreign(machine, state: state), control: control)
        return (machine, control)
    }

    @Test func listsAnAnnouncedMachineWithItsBuild() async throws {
        let (machine, _) = try await announced()

        let status = try #require(try await world.supervisor.virtualMachines().first { $0.id == machine.id })
        #expect(status.state == .running && status.workerProcessIdentifier == 900)
        #expect(status.workerBuild == "0.1.0 (cccc3333)")
        let info = try await world.supervisor.info(of: "dev")
        #expect(info.status.workerBuild == "0.1.0 (cccc3333)")
        #expect(info.status.detail?.contains("suspend or stop it to finish the update") == true)
    }

    @Test func refusesToStartDeleteRevertCloneGrowOrSnapshotALockedBundle() async throws {
        let before = try await world.createMachine("dev")
        _ = try await world.supervisor.createSnapshot(of: "dev", named: "before", includingMemory: false)
        world.bundleLock.setHolder(
            WorkerLock(pid: 900, build: "0.1.0 (cccc3333)", machine: before.id, name: "dev"),
            at: world.library.machineLock(of: before.id))
        await world.supervisor.announce(HostUpdateTests.foreign(before), control: FakeForeignControl())

        func inUse(_ operation: () async throws -> Void) async {
            do {
                try await operation()
                Issue.record("it reached a machine another worker runs")
            } catch ServiceError.machineInUse(let name, let holder) {
                #expect(name == "dev" && holder.pid == 900 && holder.build == "0.1.0 (cccc3333)")
            } catch {
                Issue.record("refused otherwise: \(error)")
            }
        }
        await inUse { _ = try await world.supervisor.startMachine(named: "dev", options: StartOptions()) }
        await inUse { try await world.supervisor.deleteMachine(named: "dev") }
        await inUse { _ = try await world.supervisor.revert("dev", to: "before") }
        await inUse { _ = try await world.supervisor.cloneMachine(CloneRequest(source: "dev", name: "copy")) }
        await inUse { _ = try await world.supervisor.createSnapshot(of: "dev", named: "s", includingMemory: false) }
        await inUse {
            _ = try await world.supervisor.growDisk(named: "dev", to: 16 << 30, job: JobID()) { _ in }
        }
        await inUse { _ = try await world.supervisor.compactDisk(named: "dev", job: JobID()) { _ in } }
        await inUse { _ = try await world.supervisor.change(.cpuCount(4), of: "dev") }
        await inUse {
            _ = try await world.supervisor.guest(.info, in: try await world.library.machine(named: "dev").id)
        }
        // `vm exec` waits for the guest agent first.
        await inUse {
            _ = try await world.supervisor.waitForGuestAgent(
                of: try await world.library.machine(named: "dev").id, upTo: .seconds(1))
        }
        #expect(world.launcher.launched.isEmpty)
        #expect(
            ServiceError.machineInUse("dev", holder: WorkerLock(pid: 900, build: "0.1.0")).description.contains(
                "Suspend it or quit its window"))

        let automatic = AutomaticSnapshots(supervisor: world.supervisor, library: world.library, gate: world.gate)
        await automatic.check(now: .now.addingTimeInterval(7 * 24 * 3600))
        #expect(try await world.supervisor.snapshotRecords(of: "dev").map(\.name) == ["before"])
    }

    // A worker of this build that has not rejoined yet holds the suspension it saved: its memory stays.
    @Test func refusesToDiscardTheMemoryOfALockedBundle() async throws {
        let machine = try await world.createMachine()
        await world.store.suspend(machine.id, UpdateWorld.suspension)
        world.bundleLock.setHolder(
            WorkerLock(pid: 900, build: "0.1.0 (cccc3333)", machine: machine.id, name: "dev"),
            at: world.library.machineLock(of: machine.id))

        await #expect(throws: ServiceError.self) {
            _ = try await world.supervisor.stop(machine.id, force: false, workspace: .take, discardingMemory: true)
        }
        #expect(await world.store.discardedSuspensions.isEmpty)
    }

    // A worker that said its machine ended takes no `end` any more: osmatesd answers as for any suspended machine.
    @Test func aMachineWhoseWorkerEndedItIsNotSentEnd() async throws {
        let (machine, control) = try await announced()
        await world.store.suspend(machine.id, UpdateWorld.suspension)
        await world.supervisor.announce(HostUpdateTests.foreign(machine, state: .suspended), control: control)

        let status = try await world.supervisor.suspendMachine(named: "dev")
        await #expect(throws: ServiceError.self) {
            _ = try await world.supervisor.stop(machine.id, force: false, workspace: .take, discardingMemory: true)
        }

        #expect(status.state == .suspended)
        #expect(control.received.isEmpty)
        world.bundleLock.setHolder(Int32?.none, at: world.library.machineLock(of: machine.id))
        _ = try await world.supervisor.stop(machine.id, force: false, workspace: .take, discardingMemory: true)
        #expect(await world.store.discardedSuspensions == [machine.id])
    }

    @Test func vmSuspendAndStopGoThroughEnd() async throws {
        let (machine, control) = try await announced()

        _ = try await world.supervisor.suspendMachine(named: "dev")
        _ = try await world.supervisor.stop(machine.id, force: false, workspace: .take, discardingMemory: false)

        #expect(control.received == [.suspend, .shutDown])
        #expect(world.launcher.terminated.isEmpty)
    }

    @Test func forgetsAForeignMachineWhoseLockIsFree() async throws {
        let (machine, control) = try await announced()
        world.bundleLock.setHolder(Int32?.none, at: world.library.machineLock(of: machine.id))
        await world.supervisor.announce(HostUpdateTests.foreign(machine, state: .suspended), control: control)

        let status = try #require(try await world.supervisor.virtualMachines().first { $0.id == machine.id })

        #expect(status.workerBuild == nil && status.state == .stopped)
        _ = try await world.supervisor.startMachine(named: "dev", options: StartOptions())
    }

    @Test func aLockHeldWithoutAnnouncementStillRefusesAStart() async throws {
        let machine = try await world.createMachine()
        world.bundleLock.setHolder(
            WorkerLock(pid: 900, build: "0.1.0 (cccc3333)"), at: world.library.machineLock(of: machine.id))

        await #expect(throws: ServiceError.machineInUse("dev", holder: WorkerLock(pid: 900, build: "0.1.0 (cccc3333)")))
        {
            _ = try await world.supervisor.startMachine(named: "dev", options: StartOptions())
        }
    }

    // After a restart of osmatesd and before its rejoin, a worker of this build holds the bundle, which a start would
    // boot twice (ADR-0010).
    @Test func aWorkerOfThisBuildThatHasNotRejoinedIsRefusedNotAdopted() async throws {
        let machine = try await world.createMachine()
        world.bundleLock.setHolder(
            WorkerLock(pid: 77, build: FakeInstalledApp.a.description, machine: machine.id, name: "dev"),
            at: world.library.machineLock(of: machine.id))

        await #expect(throws: ServiceError.self) {
            _ = try await world.supervisor.startMachine(named: "dev", options: StartOptions())
        }
        #expect(world.launcher.launched.isEmpty)
        #expect(try await world.supervisor.virtualMachines().first?.state == .stopped)
    }

    // Its own worker holds the lock: nothing it does meets another process.
    @Test func itsOwnWorkersLockRefusesNothing() async throws {
        let machine = try await world.createMachine()
        _ = try await world.run(machine, worker: 7)
        world.bundleLock.setHolder(WorkerLock(pid: 7), at: world.library.machineLock(of: machine.id))

        _ = try await world.supervisor.createSnapshot(of: "dev", named: "running", includingMemory: false)
        _ = try await world.supervisor.cloneMachine(CloneRequest(source: "dev", name: "copy"))
    }
}
