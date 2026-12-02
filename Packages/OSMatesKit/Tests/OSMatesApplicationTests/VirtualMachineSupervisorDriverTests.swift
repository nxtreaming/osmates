import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// ADR-0114: a Windows machine's cold start snapshots the stopped machine before its worker installs the app's driver
// set, once a set; a start may also ask for it, or run on the basic display.
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineSupervisorDriverTests {
    let world = UpdateWorld()
    let set = WindowsDriverSet.current

    func windows(
        _ name: String = "win", record: WindowsDriverRecord? = nil,
        _ change: (inout MachineConfiguration) -> Void = { _ in }
    ) async throws -> MachineConfiguration {
        var machine = MachineConfiguration(
            name: name, operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1600, height: 900), account: GuestAccount(user: "me"),
            lastBuild: FakeInstalledApp.a, windowsDrivers: record)
        change(&machine)
        try await world.store.update(machine)
        return machine
    }

    func start(_ name: String = "win", _ options: StartOptions = StartOptions()) async throws {
        _ = try await world.supervisor.startMachine(named: name, options: options)
    }

    func assignment(of machine: MachineConfiguration, worker: Int32 = 7) async throws -> MachineAssignment {
        try await world.supervisor.checkIn(machine.id, worker: worker, control: FakeMachineControl())
    }

    func snapshots(of machine: MachineConfiguration, _ kind: SnapshotOrigin.Kind) async throws -> [SnapshotRecord] {
        try await world.library.snapshots(of: machine).filter { $0.origin.kind == kind }
    }

    func events(of name: String = "win") async throws -> [VirtualMachineEvent.Kind] {
        try await world.supervisor.events(after: nil, of: name, waiting: .zero).map(\.kind)
    }

    func refusal(_ name: String, _ options: StartOptions) async -> String? {
        do {
            try await start(name, options)
            return nil
        } catch ServiceError.invalidInput(let reason) {
            return reason
        } catch {
            return "\(error)"
        }
    }

    @Test func snapshotsTheStoppedMachineBeforeItsWorkerInstallsTheSet() async throws {
        let machine = try await windows()

        try await start()

        let snapshot = try #require(try await snapshots(of: machine, .beforeDrivers).first)
        #expect(!snapshot.includesMemory && snapshot.windowsDrivers == nil)
        #expect(snapshot.name.hasPrefix("Before Windows drivers \(set.name), "))
        let events = try await events()
        let taken = try #require(events.firstIndex(of: .snapshotsChanged))
        let starting = try #require(events.firstIndex(of: .state(.starting, detail: nil)))
        #expect(taken < starting, "the snapshot comes before the launch: \(events)")
        #expect(world.launcher.launched == [machine.id])
        let pass = try #require(try await assignment(of: machine).spec.windowsDriverPass)
        #expect(
            pass == WindowsDriverPass(set: set.id, name: set.name, snapshot: snapshot.id, snapshotName: snapshot.name))
    }

    // ADR-0094's snapshot of the stopped machine is the undo point of both.
    @Test func aStartThatSavedForAnUpdateTakesNoSecondSnapshot() async throws {
        let machine = try await windows { $0.lastBuild = FakeInstalledApp.b }

        try await start()

        let update = try #require(try await snapshots(of: machine, .beforeUpdate).first)
        #expect(try await snapshots(of: machine, .beforeDrivers).isEmpty)
        let pass = try await assignment(of: machine).spec.windowsDriverPass
        #expect(pass?.snapshot == update.id && pass?.snapshotName == "Before OSMates 0.2.0")
    }

    // A revert takes no turn: one that ends during the driver snapshot and brings the set leaves no pass, and the
    // snapshot stays.
    @Test func aRevertDuringTheSnapshotThatBringsTheSetLeavesNoPass() async throws {
        let machine = try await windows(record: .setup()) { $0.snapshotPolicy = .none }
        _ = try await world.supervisor.createSnapshot(of: "win", named: "clean", includingMemory: false)
        var current = try await world.library.machine(named: "win")
        current.windowsDrivers = nil
        try await world.store.update(current)
        await world.store.holdStaging()
        let supervisor = world.supervisor
        let starting = Task { try await supervisor.startMachine(named: "win", options: StartOptions()) }
        try await eventually(timeout: .seconds(20)) { await world.store.heldStagingCount == 1 }

        _ = try await world.supervisor.revert("win", to: "clean")
        await world.store.releaseStaging()
        _ = try await starting.value

        #expect(try await snapshots(of: machine, .beforeDrivers).count == 1)
        #expect(try await assignment(of: machine).spec.windowsDriverPass == nil)
        #expect(try await world.library.machine(named: "win").windowsDrivers?.set == set.id)
    }

    @Test func aFailedSnapshotStartsWithoutTheDriversAndSaysWhy() async throws {
        let machine = try await windows()
        await world.store.failSnapshotStaging(with: ServiceError.storageFailed("the clone of disk.img failed"))

        try await start()

        #expect(world.launcher.launched == [machine.id])
        #expect(try await assignment(of: machine).spec.windowsDriverPass == nil)
        let events = try await events()
        #expect(
            events.contains {
                if case .automaticSnapshotFailed(let reason) = $0 {
                    reason.contains("the clone of disk.img failed")
                } else {
                    false
                }
            }, "\(events)")
        #expect(
            events.contains {
                if case .windowsDriversNotInstalled(let reason, true) = $0 {
                    reason.contains("snapshot")
                } else {
                    false
                }
            }, "\(events)")
    }

    // Installing drivers needs an undo point, so startup requires a successful snapshot.
    @Test func refusesAnInstallDriversStartWhoseSnapshotFails() async throws {
        let machine = try await windows(record: .setup())
        await world.store.failSnapshotStaging(with: ServiceError.storageFailed("the clone of disk.img failed"))

        do {
            try await start("win", StartOptions(installsDrivers: true))
            Issue.record("win started")
        } catch ServiceError.snapshotFailed(let reason) {
            #expect(reason.hasPrefix("win did not start: OSMates saves win before it installs"), "\(reason)")
        }
        #expect(world.launcher.launched.isEmpty)
        #expect(try await snapshots(of: machine, .beforeDrivers).isEmpty)
    }

    @Test func installsOnRequestWhateverTheRecordSays() async throws {
        let machine = try await windows(record: .setup())

        try await start("win", StartOptions(installsDrivers: true))

        let snapshot = try #require(try await snapshots(of: machine, .beforeDrivers).first)
        #expect(snapshot.windowsDrivers == .setup(at: snapshot.windowsDrivers?.date ?? .now))
        #expect(try await assignment(of: machine).spec.windowsDriverPass?.snapshot == snapshot.id)
    }

    @Test func passesNothingWhereTheSetIsDueNeither() async throws {
        let current = try await windows("current", record: .setup())
        let undone = try await windows("undone") { $0.windowsDriversUndone = WindowsDriverSet.current.id }
        let temporary = try await windows("temporary") {
            $0.isEphemeral = true
            $0.snapshotPolicy = .none
        }
        let basic = try await windows("basic")
        let suspended = try await windows("suspended")
        await world.store.suspend(suspended.id, UpdateWorld.suspension)

        try await start("current")
        try await start("undone")
        try await start("temporary")
        try await start("basic", StartOptions(basicDisplay: true))
        try await start("suspended")

        for (index, machine) in [current, undone, temporary, basic, suspended].enumerated() {
            let spec = try await assignment(of: machine, worker: 10 + Int32(index)).spec
            #expect(spec.windowsDriverPass == nil, "\(machine.name)")
            #expect(try await snapshots(of: machine, .beforeDrivers).isEmpty, "\(machine.name)")
        }
        #expect(try await assignment(of: basic, worker: 20).spec.basicDisplay == true)
    }

    // A revert that takes the set away keeps it from coming back by itself; the CLI's start brings it back.
    @Test func aRevertThatUndoesTheSetLeavesItToBeAskedFor() async throws {
        let machine = try await windows { $0.snapshotPolicy = .none }
        _ = try await world.supervisor.createSnapshot(of: "win", named: "old", includingMemory: false)
        var current = try await world.library.machine(named: "win")
        current.windowsDrivers = .setup()
        try await world.store.update(current)

        _ = try await world.supervisor.revert("win", to: "old")
        #expect(try await world.library.machine(named: "win").windowsDriversUndone == set.id)
        try await start()
        #expect(try await assignment(of: machine).spec.windowsDriverPass == nil)
        try await world.supervisor.report(.stopped, detail: nil, for: machine.id)

        try await start("win", StartOptions(installsDrivers: true))
        #expect(try await assignment(of: machine, worker: 8).spec.windowsDriverPass?.set == set.id)
    }

    @Test func refusesBothOptionsWhereTheyDoNotApply() async throws {
        let suspended = try await windows("suspended")
        await world.store.suspend(suspended.id, UpdateWorld.suspension)
        let linux = try await world.createMachine("linux")
        _ = try await windows("temporary") {
            $0.isEphemeral = true
            $0.snapshotPolicy = .none
        }
        _ = try await windows("win")
        _ = try await windows("server") {
            $0.operatingSystem = .linux
            $0.chosenEngine = .hypervisor
        }

        #expect(
            await refusal("suspended", StartOptions(basicDisplay: true))
                == "suspended is suspended with its virtio GPU, and resumes with it unless its saved memory is "
                + "discarded first.")
        #expect(
            await refusal("suspended", StartOptions(installsDrivers: true))
                == "suspended is suspended; its drivers install when it boots, after its saved memory is discarded.")
        #expect(
            await refusal("linux", StartOptions(basicDisplay: true))
                == "linux runs on Apple Virtualization, which has no basic display to start on.")
        #expect(
            await refusal("linux", StartOptions(installsDrivers: true))?.hasPrefix(
                "linux runs on Apple Virtualization") == true)
        #expect(
            await refusal("server", StartOptions(basicDisplay: true))
                == "server runs on the OSMates engine; only a Windows machine there has a basic display to start on.")
        #expect(
            await refusal("server", StartOptions(installsDrivers: true))
                == "server runs on the OSMates engine; only a Windows machine on the OSMates engine gets the "
                + "app's Windows drivers.")
        #expect(
            await refusal("temporary", StartOptions(installsDrivers: true))?.contains("installs no drivers") == true)
        #expect(
            await refusal("win", StartOptions(basicDisplay: true, installsDrivers: true))
                == "A start on the basic display installs no drivers.")
        #expect(world.launcher.launched.isEmpty)
        #expect(try await world.library.snapshots(of: linux).isEmpty)
    }

    @Test func refusesASpecFileThatAsksForThePass() async throws {
        let machine = try await windows()
        var spec = world.library.spec(for: machine)
        spec.windowsDriverPass = WindowsDriverPass(set: set.id, name: set.name, snapshot: UUID(), snapshotName: "x")

        await #expect(throws: ServiceError.self) { _ = try await world.supervisor.start(spec) }
        #expect(world.launcher.launched.isEmpty)
    }

    // The info says Basic Display for a run started on it, and for a fall back until the GPU or a restart ends it.
    @Test func saysWhereTheDisplayIsBasic() async throws {
        let machine = try await windows(record: .setup())
        func basicDisplay() async throws -> BasicDisplayCause? {
            try await world.supervisor.info(of: "win").basicDisplay
        }
        try await start()
        _ = try await assignment(of: machine)
        try await world.supervisor.report(.running, detail: nil, for: machine.id)
        #expect(try await basicDisplay() == nil)

        try await world.supervisor.record(.displayFellBack(reason: "the GPU stopped"), for: machine.id)
        #expect(try await basicDisplay() == .fellBack)
        try await world.supervisor.record(.displayRecovered, for: machine.id)
        #expect(try await basicDisplay() == nil)
        try await world.supervisor.record(.displayFellBack(reason: "the GPU stopped"), for: machine.id)
        try await world.supervisor.record(.restarted(inARow: nil), for: machine.id)
        #expect(try await basicDisplay() == nil)
        try await world.supervisor.report(.stopped, detail: nil, for: machine.id)

        try await start("win", StartOptions(basicDisplay: true))
        _ = try await assignment(of: machine, worker: 8)
        try await world.supervisor.report(.running, detail: nil, for: machine.id)
        #expect(try await basicDisplay() == .startedWithoutGPU)
    }

    // The run's own pass is recorded in a settings turn; a pass that did not end writes nothing.
    @Test func recordsTheResultsOfTheRunsPass() async throws {
        let machine = try await windows { $0.windowsDriversUndone = "0123456789abcdef" }
        try await start()
        let pass = try #require(try await assignment(of: machine).spec.windowsDriverPass)

        try await world.supervisor.record(
            .windowsDriversNotInstalled(reason: "Windows restarted twice", retries: true), for: machine.id)
        #expect(try await world.library.machine(named: "win").windowsDrivers == nil)

        let results = [
            WindowsDriverResult(item: .viogpudo, outcome: .kept, exitCode: 259),
            WindowsDriverResult(item: .netkvm, outcome: .failed, exitCode: 5, output: "Access is denied."),
        ]
        try await world.supervisor.record(
            .windowsDriversInstalled(WindowsDriverReport(pass, results: results)), for: machine.id)
        let recorded = try await world.library.machine(named: "win")
        #expect(recorded.windowsDrivers?.set == set.id && recorded.windowsDrivers?.snapshot == pass.snapshot)
        #expect(recorded.windowsDrivers?.results.compactMap(\.output).isEmpty == true, "no guest words")
        #expect(recorded.windowsDriversUndone == nil)
        #expect(try await events().contains { if case .windowsDriversInstalled = $0 { true } else { false } })
    }
}
