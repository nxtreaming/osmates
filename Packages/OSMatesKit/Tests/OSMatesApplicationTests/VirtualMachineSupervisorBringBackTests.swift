import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0093 points 10 and 13: the new osmatesd brings back the machines the update marked, and memory the update saved
// that does not load is discarded for a boot from the disk.
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineSupervisorBringBackTests {
    let world = UpdateWorld()

    func mark(_ machine: MachineConfiguration, _ action: AfterUpdate.Action, withoutNetwork: Bool? = nil)
        async throws
    {
        try await world.store.setAfterUpdate(
            AfterUpdate(
                action: action, version: "0.1.0", signature: "cccc3333", opensWindow: false,
                withoutNetwork: withoutNetwork),
            of: machine.id)
    }

    // The worker reports the machine running once it checked in.
    func startsWhenLaunched(_ worker: Int32 = 7) -> Task<Void, Never> {
        let (supervisor, launcher) = (world.supervisor, world.launcher)
        return Task {
            var started = 0
            while !Task.isCancelled {
                let launched = launcher.launched
                if launched.count > started, let id = launched.last {
                    started = launched.count
                    _ = try? await supervisor.checkIn(id, worker: worker, control: FakeMachineControl())
                    try? await supervisor.report(.running, detail: nil, for: id)
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    @Test func bringsBackMarkedMachinesInNameOrderAtStart() async throws {
        let late = try await world.createMachine("zeta")
        let early = try await world.createMachine("alpha")
        _ = try await world.createMachine("plain")
        try await mark(late, .start)
        try await mark(early, .resume)
        await world.store.suspend(early.id, UpdateWorld.suspension)
        let starting = startsWhenLaunched()
        defer { starting.cancel() }

        await world.host().bringBack()

        #expect(world.launcher.launched == [early.id, late.id])
        #expect(await world.host().bringBackStatus().isEmpty, "a new host knows only its own bring back")
        #expect(await world.store.afterUpdates.isEmpty)
    }

    // A finish that meets the new osmatesd as it starts sees the machines it is to bring back, not an empty list.
    @Test func answersItsBringBackOnceTheStartReadTheMarks() async throws {
        let machine = try await world.createMachine()
        try await mark(machine, .start)
        let starting = startsWhenLaunched()
        defer { starting.cancel() }
        let host = world.host(bringsBackAtStart: true)

        let asked = Task { await host.bringBackStatus() }
        try await Task.sleep(for: .milliseconds(50))
        await host.bringBack()

        #expect(await asked.value.map(\.name) == ["dev"])
        #expect(await host.bringBackStatus().map(\.step) == [.started])
    }

    @Test func skipsARunningOneAndKeepsItsFile() async throws {
        let machine = try await world.createMachine()
        try await mark(machine, .start)
        world.bundleLock.setHolder(
            WorkerLock(pid: 900, build: "0.1.0 (cccc3333)"), at: world.library.machineLock(of: machine.id))
        let host = world.host()

        await host.bringBack()

        #expect(world.launcher.launched.isEmpty)
        #expect(await world.store.afterUpdates[machine.id] != nil)
        #expect(await host.bringBackStatus().map(\.step) == [.skipped])
    }

    @Test func skipsADeletedOne() async throws {
        let machine = try await world.createMachine()
        try await mark(machine, .start)
        try await world.supervisor.deleteMachine(named: "dev")

        await world.host().bringBack()

        #expect(world.launcher.launched.isEmpty)
    }

    @Test func removesTheFileOnceTheStartIsMade() async throws {
        let machine = try await world.createMachine()
        try await mark(machine, .start)
        let starting = startsWhenLaunched()
        defer { starting.cancel() }
        let host = world.host()

        await host.bringBack()

        #expect(await world.store.afterUpdates[machine.id] == nil)
        #expect(await host.bringBackStatus() == [BringBack(name: "dev", step: .started, detail: nil)])
        let assignment = try await world.supervisor.checkIn(machine.id, worker: 7, control: FakeMachineControl())
        #expect(!assignment.opensWindow, "a machine whose window was closed comes back without it")
    }

    // A run without its network device that the update shut down comes back without it; the configuration keeps it.
    @Test func aShutDownRunWithoutItsNetworkComesBackWithoutIt() async throws {
        let machine = try await world.createMachine()
        try #require(machine.network != nil)
        try await mark(machine, .start, withoutNetwork: true)
        let starting = startsWhenLaunched()
        defer { starting.cancel() }

        await world.host().bringBack()

        #expect(world.launcher.launched == [machine.id])
        let assignment = try await world.supervisor.checkIn(machine.id, worker: 7, control: FakeMachineControl())
        #expect(assignment.spec.network == nil && !assignment.opensWindow)
        #expect(try await world.library.machine(named: "dev").network == machine.network)
    }

    // The update's memory that does not load boots the disk as the mark says, as a shut-down run comes back.
    @Test func memoryTheUpdateSavedThatDoesNotLoadBootsTheDiskWithoutTheRunsNetwork() async throws {
        let machine = try await world.createMachine()
        try #require(machine.network != nil)
        try await mark(machine, .resume, withoutNetwork: true)
        var suspension = UpdateWorld.suspension
        suspension.withoutNetwork = true
        await world.store.suspend(machine.id, suspension)

        _ = try await world.supervisor.startMachine(named: "dev", options: StartOptions())
        let first = try await world.supervisor.checkIn(machine.id, worker: 7, control: FakeMachineControl())
        #expect(first.spec.savedState == .suspension && first.spec.network == nil)
        try await world.supervisor.report(
            WorkerReport(
                .suspended, detail: "The saved memory did not load.", worker: 7, restoreFailure: "invalid argument",
                suspension: suspension),
            for: machine.id)

        try await world.eventually { world.launcher.launched.count == 2 }
        let second = try await world.supervisor.checkIn(machine.id, worker: 8, control: FakeMachineControl())
        #expect(second.spec.savedState == nil && second.spec.network == nil)
        #expect(try await world.library.machine(named: "dev").network == machine.network)
    }

    @Test func memoryTheUpdateSavedThatDoesNotLoadBootsTheDisk() async throws {
        let machine = try await world.createMachine()
        try await mark(machine, .resume)
        await world.store.suspend(machine.id, UpdateWorld.suspension)

        _ = try await world.supervisor.startMachine(named: "dev", options: StartOptions())
        let first = try await world.supervisor.checkIn(machine.id, worker: 7, control: FakeMachineControl())
        #expect(first.spec.savedState == .suspension)
        try await world.supervisor.report(
            WorkerReport(
                .suspended, detail: "The saved memory did not load.", worker: 7,
                restoreFailure: "Virtualization.framework refused it: invalid argument",
                suspension: UpdateWorld.suspension),
            for: machine.id)

        try await world.eventually { world.launcher.launched.count == 2 }
        #expect(await world.store.discardedSuspensions == [machine.id])
        let second = try await world.supervisor.checkIn(machine.id, worker: 8, control: FakeMachineControl())
        #expect(second.spec.savedState == nil)
        try await world.supervisor.report(.running, detail: nil, for: machine.id)
        let detail = try #require(try await world.supervisor.info(of: "dev").status.detail)
        #expect(detail.contains("saved by OSMates 0.1.0 for the update, does not load in OSMates 0.2.0"))
        #expect(detail.contains("invalid argument") && detail.contains("started from its disk"))
        let events = try await world.supervisor.events(after: nil, of: "dev", waiting: .zero).map(\.kind)
        #expect(events.contains(.suspensionDiscarded))
    }

    @Test func aSuspensionRecordTheNewBuildCannotReadBootsTheDisk() async throws {
        let machine = try await world.createMachine()
        try await mark(machine, .resume)
        await world.store.suspendUnreadably(machine.id, because: "keyNotFound(withoutNetwork)")

        _ = try await world.supervisor.startMachine(named: "dev", options: StartOptions())
        let assignment = try await world.supervisor.checkIn(machine.id, worker: 7, control: FakeMachineControl())
        try await world.supervisor.report(.running, detail: nil, for: machine.id)

        #expect(assignment.spec.savedState == nil)
        #expect(await world.store.discardedSuspensions == [machine.id])
        let detail = try #require(try await world.supervisor.info(of: "dev").status.detail)
        #expect(detail.contains("cannot be read by OSMates 0.2.0") && detail.contains("keyNotFound(withoutNetwork)"))
        #expect(await world.store.afterUpdates[machine.id] == nil)
    }

    // ADR-0064 point 16 stays for memory the person saved.
    @Test func aPersonsSuspensionThatDoesNotLoadStaysSuspended() async throws {
        let machine = try await world.createMachine()
        await world.store.suspend(machine.id, UpdateWorld.suspension)

        _ = try await world.supervisor.startMachine(named: "dev", options: StartOptions())
        _ = try await world.supervisor.checkIn(machine.id, worker: 7, control: FakeMachineControl())
        try await world.supervisor.report(
            WorkerReport(
                .suspended, detail: "It stays suspended.", worker: 7, restoreFailure: "invalid argument",
                suspension: UpdateWorld.suspension),
            for: machine.id)
        try await Task.sleep(for: .milliseconds(100))

        #expect(world.launcher.launched.count == 1)
        #expect(await world.store.discardedSuspensions.isEmpty)
        #expect(try await world.supervisor.info(of: "dev").status.state == .suspended)
    }

    @Test func anyStartOfAMachineWhoseUpdateMemoryCannotBeReadBootsTheDisk() async throws {
        let machine = try await world.createMachine()
        try await mark(machine, .resume)
        await world.store.suspendUnreadably(machine.id, because: "dataCorrupted")

        _ = try await world.supervisor.startMachine(named: "dev", options: StartOptions())

        #expect(await world.store.discardedSuspensions == [machine.id])
        #expect(await world.store.afterUpdates[machine.id] == nil)
    }

    // As another version ran it: its start saves it first (ADR-0094).
    func lastRanOnB(_ machine: MachineConfiguration) async throws {
        var current = try await world.library.machine(named: machine.name)
        current.lastBuild = FakeInstalledApp.b
        try await world.store.update(current)
    }

    @Test func savesAMarkedMachineBeforeItComesBack() async throws {
        let machine = try await world.createMachine()
        try await lastRanOnB(machine)
        try await mark(machine, .resume)
        await world.store.suspend(machine.id, UpdateWorld.suspension)
        let starting = startsWhenLaunched()
        defer { starting.cancel() }
        let host = world.host()

        await host.bringBack()

        let saved = try await world.library.snapshots(of: machine).filter { $0.origin.kind == .beforeUpdate }
        #expect(saved.map(\.name) == ["Before OSMates 0.2.0"])
        #expect(world.launcher.launched == [machine.id])
        let back = try #require(await host.bringBackStatus().first)
        #expect(back.step == .started, "\(back)")
        #expect(back.detail?.hasPrefix("Saved as snapshot \"Before OSMates 0.2.0\" first. Resumed") == true, "\(back)")
        #expect(await world.store.afterUpdates[machine.id] == nil)
    }

    @Test func aMarkedMachineWhoseSnapshotFailsKeepsItsMark() async throws {
        let machine = try await world.createMachine()
        try await lastRanOnB(machine)
        try await mark(machine, .resume)
        await world.store.suspend(machine.id, UpdateWorld.suspension)
        await world.store.failSnapshotStaging(with: ServiceError.storageFailed("the clone of disk.img failed"))
        let host = world.host()

        await host.bringBack()

        #expect(world.launcher.launched.isEmpty)
        let back = try #require(await host.bringBackStatus().first)
        #expect(back.step == .failed, "\(back)")
        #expect(back.detail?.contains("dev did not start") == true, "\(back)")
        #expect(back.detail?.contains("the clone of disk.img failed") == true, "\(back)")
        #expect(await world.store.afterUpdates[machine.id] != nil)
        #expect(await world.store.suspensions[machine.id] != nil)
        #expect(try await world.library.machine(named: "dev").lastBuild?.isIdentical(to: FakeInstalledApp.b) == true)
    }

    @Test func aShutDownLinuxMachineGetsANewSeed() async throws {
        let machine = try await world.createMachine()
        try await mark(machine, .start)
        let starting = startsWhenLaunched()
        defer { starting.cancel() }

        await world.host().bringBack()

        #expect(await world.store.rewrittenSeeds[machine.id]?.count == 1)
    }

    static func macOS(_ store: FakeMachineStore, answered: Bool?) async throws -> MachineConfiguration {
        var machine = MachineConfiguration(
            name: "mac", operatingSystem: .macOS, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1920, height: 1200, scale: 2), account: GuestAccount(user: "ana"))
        machine.agentAnsweredInLastRun = answered
        try await store.update(machine)
        return machine
    }

    @Test func macOSGetsTheToolsShareOnlyAfterARunWithoutItsAgent() async throws {
        let fresh = try await Self.macOS(world.store, answered: nil)

        _ = try await world.supervisor.startMachine(named: "mac", options: StartOptions())
        let first = try await world.supervisor.checkIn(fresh.id, worker: 7, control: FakeMachineControl())
        #expect(first.spec.macGuestTools == true)
        try await world.supervisor.report(.running, detail: nil, for: fresh.id)
        try await world.supervisor.record(.agentConnected(agent: "osmates-agent 0.2.0"), for: fresh.id)
        try await world.eventually {
            await world.store.configurations[fresh.id]?.agentAnsweredInLastRun == true
        }
        try await world.supervisor.report(.stopped, detail: nil, for: fresh.id)

        _ = try await world.supervisor.startMachine(named: "mac", options: StartOptions())
        let second = try await world.supervisor.checkIn(fresh.id, worker: 8, control: FakeMachineControl())
        #expect(second.spec.macGuestTools == false)
        #expect(await world.store.configurations[fresh.id]?.agentAnsweredInLastRun == false, "a new run")
    }

    @Test func aMemorySnapshotKeepsTheToolsShareOfItsRun() async throws {
        let machine = try await Self.macOS(world.store, answered: true)
        _ = try await world.supervisor.startMachine(named: "mac", options: StartOptions())
        let run = try await world.supervisor.checkIn(machine.id, worker: 7, control: FakeMachineControl())
        try #require(run.spec.macGuestTools == false)
        try await world.supervisor.report(.running, detail: nil, for: machine.id)

        let snapshot = try await world.supervisor.createSnapshot(of: "mac", named: "memory", includingMemory: true)
        try await world.supervisor.report(.stopped, detail: nil, for: machine.id)
        #expect(await world.store.configurations[machine.id]?.agentAnsweredInLastRun == false, "a cold boot has it")
        _ = try await world.supervisor.revert("mac", to: "memory")
        let reverted = try await world.supervisor.checkIn(machine.id, worker: 8, control: FakeMachineControl())

        #expect(snapshot.macGuestTools == false)
        #expect(reverted.spec.macGuestTools == false, "the share as the saved run had it, not as a cold boot would")
    }

    @Test func aResumeKeepsTheSuspensionsToolsShare() async throws {
        let machine = try await Self.macOS(world.store, answered: true)
        var suspension = UpdateWorld.suspension
        suspension.macGuestTools = true
        await world.store.suspend(machine.id, suspension)

        _ = try await world.supervisor.startMachine(named: "mac", options: StartOptions())
        let assignment = try await world.supervisor.checkIn(machine.id, worker: 7, control: FakeMachineControl())

        #expect(assignment.spec.savedState == .suspension && assignment.spec.macGuestTools == true)
        #expect(await world.store.configurations[machine.id]?.agentAnsweredInLastRun == true, "the same run")
    }
}
