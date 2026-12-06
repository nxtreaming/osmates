import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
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
    func startsWhenLaunched(_ worker: Int32 = 7) -> Task<Void, any Error> {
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
                try await Task.sleep(for: .milliseconds(5))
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

        try await eventually(timeout: .seconds(20)) { world.launcher.launched.count == 2 }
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

        try await eventually(timeout: .seconds(20)) { world.launcher.launched.count == 2 }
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
        #expect(first.spec.guestTools == true)
        try await world.supervisor.report(.running, detail: nil, for: fresh.id)
        try await world.supervisor.record(.agentConnected(agent: "osmates-agent 0.2.0"), for: fresh.id)
        try await eventually(timeout: .seconds(20)) {
            await world.store.configurations[fresh.id]?.agentAnsweredInLastRun == true
        }
        try await world.supervisor.report(.stopped, detail: nil, for: fresh.id)

        _ = try await world.supervisor.startMachine(named: "mac", options: StartOptions())
        let second = try await world.supervisor.checkIn(fresh.id, worker: 8, control: FakeMachineControl())
        #expect(second.spec.guestTools == false)
        #expect(await world.store.configurations[fresh.id]?.agentAnsweredInLastRun == false, "a new run")
    }

    @Test func aMemorySnapshotKeepsTheToolsShareOfItsRun() async throws {
        let machine = try await Self.macOS(world.store, answered: true)
        _ = try await world.supervisor.startMachine(named: "mac", options: StartOptions())
        let run = try await world.supervisor.checkIn(machine.id, worker: 7, control: FakeMachineControl())
        try #require(run.spec.guestTools == false)
        try await world.supervisor.report(.running, detail: nil, for: machine.id)

        let snapshot = try await world.supervisor.createSnapshot(of: "mac", named: "memory", includingMemory: true)
        try await world.supervisor.report(.stopped, detail: nil, for: machine.id)
        #expect(await world.store.configurations[machine.id]?.agentAnsweredInLastRun == false, "a cold boot has it")
        _ = try await world.supervisor.revert("mac", to: "memory")
        let reverted = try await world.supervisor.checkIn(machine.id, worker: 8, control: FakeMachineControl())

        #expect(snapshot.guestTools == false)
        #expect(reverted.spec.guestTools == false, "the share as the saved run had it, not as a cold boot would")
    }

    @Test func aResumeKeepsTheSuspensionsToolsShare() async throws {
        let machine = try await Self.macOS(world.store, answered: true)
        var suspension = UpdateWorld.suspension
        suspension.guestTools = true
        await world.store.suspend(machine.id, suspension)

        _ = try await world.supervisor.startMachine(named: "mac", options: StartOptions())
        let assignment = try await world.supervisor.checkIn(machine.id, worker: 7, control: FakeMachineControl())

        #expect(assignment.spec.savedState == .suspension && assignment.spec.guestTools == true)
        #expect(await world.store.configurations[machine.id]?.agentAnsweredInLastRun == false, "a launch begins a run")
    }

    // ADR-0117: an imported Windows machine's OSMATES disc follows the same rule, in the spec's discs too.
    static func imported(_ store: FakeMachineStore, answered: Bool?) async throws -> MachineConfiguration {
        var machine = MachineConfiguration(
            name: "win", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1920, height: 1200), account: GuestAccount(user: ""),
            windowsDrivers: .setup(),
            imported: ImportRecord(.sample(), identity: .kept))
        machine.agentAnsweredInLastRun = answered
        try await store.update(machine)
        return machine
    }

    func discs(_ spec: VirtualMachineSpec) -> [URL] {
        (spec.discDrives ?? []).filter(\.required).compactMap(\.disc)
    }

    @Test func anImportGetsItsDiscAtColdStartsUntilARunWithItsAgent() async throws {
        let machine = try await Self.imported(world.store, answered: nil)
        let disc = world.library.bundle(of: machine).agentDisc

        _ = try await world.supervisor.startMachine(named: "win", options: StartOptions())
        let first = try await world.supervisor.checkIn(machine.id, worker: 7, control: FakeMachineControl())
        #expect(first.spec.guestTools == true && discs(first.spec) == [disc])
        try await world.supervisor.report(.running, detail: nil, for: machine.id)
        try await world.supervisor.report(.stopped, detail: nil, for: machine.id)

        _ = try await world.supervisor.startMachine(named: "win", options: StartOptions())
        let second = try await world.supervisor.checkIn(machine.id, worker: 8, control: FakeMachineControl())
        #expect(discs(second.spec) == [disc], "that run had no agent")
        try await world.supervisor.report(.running, detail: nil, for: machine.id)
        try await world.supervisor.record(.agentConnected(agent: "osmates-agent 0.2.0"), for: machine.id)
        try await eventually(timeout: .seconds(20)) {
            await world.store.configurations[machine.id]?.agentAnsweredInLastRun == true
        }
        try await world.supervisor.report(.stopped, detail: nil, for: machine.id)

        _ = try await world.supervisor.startMachine(named: "win", options: StartOptions())
        let third = try await world.supervisor.checkIn(machine.id, worker: 9, control: FakeMachineControl())
        #expect(third.spec.guestTools == false && discs(third.spec).isEmpty)
    }

    @Test func aResumeAfterTheAgentAnsweredKeepsTheDiscItWasSavedWith() async throws {
        let machine = try await Self.imported(world.store, answered: true)
        var suspension = UpdateWorld.suspension
        suspension.guestTools = true
        await world.store.suspend(machine.id, suspension)

        _ = try await world.supervisor.startMachine(named: "win", options: StartOptions())
        let assignment = try await world.supervisor.checkIn(machine.id, worker: 7, control: FakeMachineControl())

        #expect(assignment.spec.savedState == .suspension)
        #expect(discs(assignment.spec) == [world.library.bundle(of: machine).agentDisc], "the shape it was saved with")
        #expect(await world.store.configurations[machine.id]?.agentAnsweredInLastRun == false)
        try await world.supervisor.report(.running, detail: nil, for: machine.id)
        try await world.supervisor.record(.agentConnected(agent: "osmates-agent 0.2.0"), for: machine.id)
        try await eventually(timeout: .seconds(20)) {
            await world.store.configurations[machine.id]?.agentAnsweredInLastRun == true
        }
    }

    @Test func aMemorySnapshotFromBeforeTheAgentRevertsWithTheDisc() async throws {
        let machine = try await Self.imported(world.store, answered: nil)
        _ = try await world.supervisor.startMachine(named: "win", options: StartOptions())
        let run = try await world.supervisor.checkIn(machine.id, worker: 7, control: FakeMachineControl())
        try #require(run.spec.guestTools == true)
        try await world.supervisor.report(.running, detail: nil, for: machine.id)
        let snapshot = try await world.supervisor.createSnapshot(of: "win", named: "before", includingMemory: true)
        try await world.supervisor.record(.agentConnected(agent: "osmates-agent 0.2.0"), for: machine.id)
        try await eventually(timeout: .seconds(20)) {
            await world.store.configurations[machine.id]?.agentAnsweredInLastRun == true
        }
        try await world.supervisor.report(.stopped, detail: nil, for: machine.id)

        _ = try await world.supervisor.revert("win", to: "before")
        let reverted = try await world.supervisor.checkIn(machine.id, worker: 8, control: FakeMachineControl())

        #expect(snapshot.guestTools == true)
        #expect(discs(reverted.spec) == [world.library.bundle(of: machine).agentDisc])
        #expect(await world.store.configurations[machine.id]?.agentAnsweredInLastRun == false, "a launch begins a run")
    }

    @Test func anImportsAccountIsTheFirstWindowsUserItsAgentReports() async throws {
        let machine = try await Self.imported(world.store, answered: nil)
        _ = try await world.supervisor.startMachine(named: "win", options: StartOptions())
        _ = try await world.supervisor.checkIn(machine.id, worker: 7, control: FakeMachineControl())
        try await world.supervisor.report(.running, detail: nil, for: machine.id)

        try await world.supervisor.record(.signedIn(user: "a/b"), for: machine.id)
        try await world.supervisor.record(.signedIn(user: "John Smith"), for: machine.id)
        try await eventually(timeout: .seconds(20)) {
            await world.store.configurations[machine.id]?.account.user == "John Smith"
        }
        try await world.supervisor.record(.signedIn(user: "jdoe"), for: machine.id)
        try await world.supervisor.record(.agentConnected(agent: "osmates-agent 0.2.0"), for: machine.id)
        try await eventually(timeout: .seconds(20)) {
            await world.store.configurations[machine.id]?.agentAnsweredInLastRun == true
        }
        #expect(await world.store.configurations[machine.id]?.account.user == "John Smith", "once")
    }

    @Test func anImportWhoseAgentNeverAnsweredIsToldOfTheDisc() async throws {
        let machine = try await Self.imported(world.store, answered: nil)
        let control = FakeMachineControl()
        control.reportedAgentStatus = GuestAgentStatus(problem: "The guest agent has not answered.")
        _ = try await world.supervisor.startMachine(named: "win", options: StartOptions())
        _ = try await world.supervisor.checkIn(machine.id, worker: 7, control: control)
        try await world.supervisor.report(.running, detail: nil, for: machine.id)

        let error = await world.supervisor.agentWaitEnded(machine.id, .guestAgentUnavailable("Nothing answered."))
        #expect(error == .guestAgentNeverAnswered(machine: "win", system: .windows, imported: true))
        #expect(error.description.hasSuffix(AgentDisc.windowsNeverAnsweredHint))
        #expect(try await world.supervisor.info(of: "win").agentNeverAnswered)
    }

    // A delete forgets that the wait ended, since the same system UUID comes back with the machine imported again.
    @Test func anImportAgainIsNotToldOfTheDiscBeforeItRuns() async throws {
        let machine = try await Self.imported(world.store, answered: nil)
        _ = try await world.supervisor.startMachine(named: "win", options: StartOptions())
        _ = try await world.supervisor.checkIn(machine.id, worker: 7, control: FakeMachineControl())
        try await world.supervisor.report(.running, detail: nil, for: machine.id)
        _ = await world.supervisor.agentWaitEnded(machine.id, .guestAgentUnavailable("Nothing answered."))
        try await world.supervisor.report(.stopped, detail: nil, for: machine.id)
        try await world.supervisor.deleteMachine(named: "win")

        try await world.store.update(machine)
        _ = try await world.supervisor.startMachine(named: "win", options: StartOptions())
        _ = try await world.supervisor.checkIn(machine.id, worker: 8, control: FakeMachineControl())

        #expect(try await world.supervisor.info(of: "win").agentNeverAnswered == false)
    }

    // ADR-0147: an imported Linux machine's disc is a read-only disk on Virtualization.framework, until its agent
    // answered in a run, and macOS' agent comes from the share.
    static func importedLinux(_ store: FakeMachineStore, answered: Bool?) async throws -> MachineConfiguration {
        var machine = MachineConfiguration(
            name: "deb", operatingSystem: .linux, cpuCount: 2, memorySize: 2 << 30, diskSize: 32 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()), account: GuestAccount(user: ""),
            imported: ImportRecord(.linuxSample(), identity: .kept))
        machine.agentAnsweredInLastRun = answered
        try await store.update(machine)
        return machine
    }

    static func importedMac(_ store: FakeMachineStore) async throws -> MachineConfiguration {
        let machine = MachineConfiguration(
            name: "mac", operatingSystem: .macOS, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1920, height: 1200), account: GuestAccount(user: ""),
            imported: ImportRecord(.macOSSample(), identity: .kept))
        try await store.update(machine)
        return machine
    }

    @Test func anImportedLinuxGetsItsDiscUntilItsAgentAnswers() async throws {
        let machine = try await Self.importedLinux(world.store, answered: nil)
        let disc = world.library.bundle(of: machine).agentDisc

        _ = try await world.supervisor.startMachine(named: "deb", options: StartOptions())
        let first = try await world.supervisor.checkIn(machine.id, worker: 7, control: FakeMachineControl())
        #expect(first.spec.guestTools == true && first.spec.disks.last == DiskSpec(image: disc, readOnly: true))
        #expect(!first.spec.disks.contains { $0.image == world.library.bundle(of: machine).seed })
        try await world.supervisor.report(.running, detail: nil, for: machine.id)
        try await world.supervisor.record(.agentConnected(agent: "osmates-agent 0.2.0"), for: machine.id)
        try await eventually(timeout: .seconds(20)) {
            await world.store.configurations[machine.id]?.agentAnsweredInLastRun == true
        }
        try await world.supervisor.report(.stopped, detail: nil, for: machine.id)

        _ = try await world.supervisor.startMachine(named: "deb", options: StartOptions())
        let second = try await world.supervisor.checkIn(machine.id, worker: 8, control: FakeMachineControl())
        #expect(second.spec.guestTools == false && !second.spec.disks.contains { $0.image == disc })
        #expect(await world.store.rewrittenSeeds[machine.id] == nil, "no seed, now or later")
    }

    @Test func anImportedLinuxIsToldOfOSMATES() async throws {
        let machine = try await Self.importedLinux(world.store, answered: nil)
        let control = FakeMachineControl()
        control.reportedAgentStatus = GuestAgentStatus(problem: "The guest agent has not answered.")
        _ = try await world.supervisor.startMachine(named: "deb", options: StartOptions())
        _ = try await world.supervisor.checkIn(machine.id, worker: 7, control: control)
        try await world.supervisor.report(.running, detail: nil, for: machine.id)

        let error = await world.supervisor.agentWaitEnded(machine.id, .guestAgentUnavailable("Nothing answered."))
        #expect(error == .guestAgentNeverAnswered(machine: "deb", system: .linux, imported: true))
        #expect(error.description.hasSuffix(AgentDisc.linuxInstallCommand))
        #expect(try await world.supervisor.info(of: "deb").agentNeverAnswered)
    }

    @Test func anImportedMacOSIsToldOfThePackage() async throws {
        let machine = try await Self.importedMac(world.store)
        _ = try await world.supervisor.startMachine(named: "mac", options: StartOptions())
        let run = try await world.supervisor.checkIn(machine.id, worker: 7, control: FakeMachineControl())
        #expect(run.spec.guestTools == true && run.spec.guestToolsDisc == nil)
        try await world.supervisor.report(.running, detail: nil, for: machine.id)

        let error = await world.supervisor.agentWaitEnded(machine.id, .guestAgentUnavailable("Nothing answered."))
        #expect(error == .guestAgentNeverAnswered(machine: "mac", system: .macOS, imported: true))
        #expect(error.description.hasSuffix(AgentDisc.macOSNeverAnsweredHint))
    }

    // Each system's rule: a Windows user name for Windows, POSIX's portable one for Linux and macOS (ADR-0147 point 3).
    @Test func accountFillsByEachSystemsRule() async throws {
        let machine = try await Self.importedLinux(world.store, answered: nil)
        _ = try await world.supervisor.startMachine(named: "deb", options: StartOptions())
        _ = try await world.supervisor.checkIn(machine.id, worker: 7, control: FakeMachineControl())
        try await world.supervisor.report(.running, detail: nil, for: machine.id)

        try await world.supervisor.record(.signedIn(user: "John Smith"), for: machine.id)
        try await world.supervisor.record(.signedIn(user: "me"), for: machine.id)
        try await eventually(timeout: .seconds(20)) {
            await world.store.configurations[machine.id]?.account.user == "me"
        }
        try await world.supervisor.record(.signedIn(user: "other"), for: machine.id)
        try await world.supervisor.record(.agentConnected(agent: "osmates-agent 0.2.0"), for: machine.id)
        try await eventually(timeout: .seconds(20)) {
            await world.store.configurations[machine.id]?.agentAnsweredInLastRun == true
        }
        #expect(await world.store.configurations[machine.id]?.account.user == "me", "once")
    }

    // A clone takes no import record and no disc, and one made before the first sign-in fills its account as the
    // import does (ADR-0117).
    @Test func aCloneOfAnImportIsAPlainWindowsMachineWhoseAccountFills() async throws {
        let machine = try await Self.imported(world.store, answered: true)
        let clone = try await world.supervisor.clone(CloneRequest(source: "win", name: "copy"))
        #expect(clone.imported == nil && clone.account.user.isEmpty)

        _ = try await world.supervisor.startMachine(named: "copy", options: StartOptions())
        let run = try await world.supervisor.checkIn(clone.id, worker: 7, control: FakeMachineControl())
        #expect(discs(run.spec).isEmpty && run.spec.guestToolsDisc == nil)
        try await world.supervisor.report(.running, detail: nil, for: clone.id)
        try await world.supervisor.record(.signedIn(user: "me"), for: clone.id)
        try await eventually(timeout: .seconds(20)) {
            await world.store.configurations[clone.id]?.account.user == "me"
        }
        #expect(await world.store.configurations[machine.id]?.account.user == "")
    }
}
