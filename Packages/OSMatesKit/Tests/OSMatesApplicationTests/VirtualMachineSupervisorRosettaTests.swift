import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0134 decisions 3, 4 and 7: osmatesd asks the Mac for Rosetta at each start of a run with it, gives saved memory
// the share it was saved with, and keeps what the start and the guest answered for `vm info`.
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineSupervisorRosettaTests {
    let availability: Locked<RosettaAvailability>
    let world: UpdateWorld

    init() {
        let availability = Locked(RosettaAvailability.installed)
        self.availability = availability
        world = UpdateWorld(rosettaAvailability: { availability.value })
    }

    func answer(_ answer: RosettaAvailability) {
        availability.withLock { $0 = answer }
    }

    func linux(_ name: String = "dev", rosetta: Bool = true) async throws -> MachineConfiguration {
        _ = try await world.createMachine(name)
        _ = try await world.supervisor.change(.snapshotPolicy(SnapshotPolicyEdit(.none)), of: name)
        if rosetta {
            _ = try await world.supervisor.change(.rosetta(true), of: name)
        }
        return try await world.library.machine(named: name)
    }

    func checkIn(_ machine: MachineConfiguration, worker: Int32 = 7, control: FakeMachineControl = FakeMachineControl())
        async throws -> MachineAssignment
    {
        let assignment = try await world.supervisor.checkIn(machine.id, worker: worker, control: control)
        try await world.supervisor.report(.running, detail: nil, for: machine.id)
        return assignment
    }

    func start(_ machine: MachineConfiguration) async throws -> MachineAssignment {
        _ = try await world.supervisor.startMachine(named: machine.name)
        return try await checkIn(machine)
    }

    func events(_ name: String) async throws -> [VirtualMachineEvent.Kind] {
        try await world.supervisor.events(after: nil, of: name, waiting: .zero).map(\.kind)
    }

    func info(_ name: String) async throws -> MachineInfo {
        try await world.supervisor.info(of: name)
    }

    func memorySnapshot(of machine: MachineConfiguration, rosetta: Bool?) async throws -> SnapshotRecord {
        var warm = SnapshotRecord(
            name: "warm", includesMemory: true, hostBuild: "26A434", hardware: machine.hardware, networkPath: .direct)
        warm.rosetta = rosetta
        warm.discController = false
        try await world.store.commitSnapshot(warm, screen: nil, of: machine.id)
        return warm
    }

    @Test func startsWithRosettaWhenTheMacHasIt() async throws {
        let dev = try await linux()

        let assignment = try await start(dev)

        #expect(assignment.spec.rosetta == true)
        #expect(try await info("dev").status.detail == nil)
        #expect(try await !events("dev").contains { if case .rosettaUnavailable = $0 { true } else { false } })
        #expect(
            try await info("dev").rosetta == RosettaStatus(on: true, availability: .installed, inThisRun: true))
    }

    // The machine starts all the same, and its detail, an event and `vm info` say why it has no Rosetta.
    @Test(arguments: [RosettaAvailability.notInstalled, .notSupported])
    func startsWithoutRosettaWhenTheMacLacksIt(_ missing: RosettaAvailability) async throws {
        let dev = try await linux()
        answer(missing)

        let assignment = try await start(dev)

        #expect(assignment.spec.rosetta == nil)
        #expect(try await info("dev").status.detail == missing.startNote)
        #expect(try await events("dev").contains(.rosettaUnavailable(missing)))
        #expect(try await info("dev").rosetta == RosettaStatus(on: true, availability: missing, inThisRun: false))
        #expect(try await world.library.machine(named: "dev").rosetta == true, "the setting stays")
    }

    // A machine without the setting is not asked about, and its info says it is off.
    @Test func aMachineWithoutTheSettingStartsWithoutTheShareAndNoNote() async throws {
        let dev = try await linux(rosetta: false)
        answer(.notSupported)

        let assignment = try await start(dev)

        #expect(assignment.spec.rosetta == nil)
        #expect(try await info("dev").status.detail == nil)
        #expect(
            try await info("dev").rosetta == RosettaStatus(on: false, availability: .notSupported, inThisRun: false))
    }

    @Test func resumesWithTheRosettaItsMemoryHad() async throws {
        let off = try await linux("off", rosetta: false)
        var saved = UpdateWorld.suspension
        saved.rosetta = true
        await world.store.suspend(off.id, saved)
        let on = try await linux("on")
        await world.store.suspend(on.id, UpdateWorld.suspension)

        _ = try await world.supervisor.startMachine(named: "off")
        let resumed = try await checkIn(off, worker: 7)
        _ = try await world.supervisor.startMachine(named: "on")
        let without = try await checkIn(on, worker: 8)

        #expect(resumed.spec.savedState == .suspension && resumed.spec.rosetta == true)
        #expect(without.spec.savedState == .suspension && without.spec.rosetta == nil)
        #expect(
            try await info("off").rosetta == RosettaStatus(on: false, availability: .installed, inThisRun: true))
    }

    // The suspension stays until the person starts the machine from its disk, which cold starts without Rosetta.
    @Test func refusesASuspensionThatNeedsRosettaTheMacLacks() async throws {
        let dev = try await linux()
        var saved = UpdateWorld.suspension
        saved.rosetta = true
        await world.store.suspend(dev.id, saved)
        answer(.notInstalled)

        let refusal = ServiceError.rosettaNeededBySavedMemory(machine: "dev", availability: .notInstalled)
        await #expect(throws: refusal) { try await world.supervisor.startMachine(named: "dev") }

        #expect(refusal.explanation.actions == [.startFromDisk(machine: "dev")])
        #expect(
            refusal.description
                == "dev's saved memory has Rosetta, which this Mac doesn't have now: Rosetta for Linux isn't installed "
                + "on this Mac. Start it from its disk.")
        #expect(world.launcher.launched.isEmpty)
        #expect(await world.store.suspensions[dev.id] == saved)
        #expect(try await info("dev").status.state == .suspended)

        _ = try await world.supervisor.stop(dev.id, force: false, workspace: .take, discardingMemory: true)
        let assignment = try await start(dev)
        #expect(assignment.spec.savedState == nil && assignment.spec.rosetta == nil)
        #expect(try await info("dev").status.detail == RosettaAvailability.notInstalled.startNote)
    }

    @Test func revertToMemoryKeepsItsRosetta() async throws {
        let dev = try await linux(rosetta: false)
        let warm = try await memorySnapshot(of: dev, rosetta: true)

        _ = try await world.supervisor.revert("dev", to: "warm")
        let assignment = try await checkIn(dev)

        #expect(assignment.spec.savedState != nil && assignment.spec.rosetta == true)
        #expect(await world.store.reverts.map(\.snapshot) == [warm.id])
    }

    // The setting does not add the share to memory saved without it.
    @Test func revertToMemoryWithoutRosettaLeavesItOut() async throws {
        let dev = try await linux()
        _ = try await memorySnapshot(of: dev, rosetta: nil)

        _ = try await world.supervisor.revert("dev", to: "warm")
        let assignment = try await checkIn(dev)

        #expect(assignment.spec.savedState != nil && assignment.spec.rosetta == nil)
    }

    // Memory with the share does not restore without it: the reverted disk starts, as when memory does not load, and
    // the snapshot keeps its memory.
    @Test(arguments: [false, true])
    func revertToMemoryWithRosettaOnAMacWithoutItStartsTheDisk(running: Bool) async throws {
        let dev = try await linux()
        let warm = try await memorySnapshot(of: dev, rosetta: true)
        if running {
            let control = FakeMachineControl()
            let supervisor = world.supervisor
            control.onPowerOff = { Task { try? await supervisor.report(.stopped, detail: nil, for: dev.id) } }
            _ = try await world.supervisor.startMachine(named: "dev")
            _ = try await checkIn(dev, control: control)
        }
        answer(.notInstalled)

        _ = try await world.supervisor.revert("dev", to: "warm")
        let assignment = try await checkIn(dev, worker: 8)

        #expect(assignment.spec.savedState == nil && assignment.spec.rosetta == nil)
        #expect(
            try await info("dev").status.detail
                == "Started from warm's disk: its memory has Rosetta, which this Mac doesn't have now. "
                + (RosettaAvailability.notInstalled.startNote ?? ""))
        #expect(await world.store.reverts.map(\.snapshot) == [warm.id])
        #expect(try await world.library.snapshots(of: dev).first { $0.id == warm.id }?.includesMemory == true)
    }

    // The revert's own write tells the guest it booted, before the start hands the agent its notice (ADR-0131 point 11).
    @Test func revertThatLeavesRosettasMemoryOutTellsTheGuestItBooted() async throws {
        let dev = try await linux()
        _ = try await memorySnapshot(of: dev, rosetta: true)
        answer(.notInstalled)

        _ = try await world.supervisor.revert("dev", to: "warm")
        let assignment = try await checkIn(dev)

        #expect(assignment.guestNotice?.revert?.booted == true)
        let revert = try #require(try await world.library.machine(named: "dev").guestNotice?.revert)
        #expect(revert.booted && revert.includesMemory)
        #expect(revert.reason == "it has Rosetta, which this Mac doesn't have now")
    }

    @Test func memorySnapshotRecordsTheRunsRosetta() async throws {
        let dev = try await linux()
        _ = try await start(dev)

        let running = try await world.supervisor.createSnapshot(of: "dev", named: "running", includingMemory: true)
        let disk = try await world.supervisor.createSnapshot(of: "dev", named: "disk", includingMemory: false)

        #expect(running.rosetta == true && disk.rosetta == nil)

        // The run's share, not the setting: this run started on a Mac without Rosetta.
        try await world.supervisor.report(.stopped, detail: nil, for: dev.id)
        answer(.notInstalled)
        _ = try await world.supervisor.startMachine(named: "dev")
        _ = try await checkIn(dev, worker: 8)
        answer(.installed)
        let without = try await world.supervisor.createSnapshot(of: "dev", named: "without", includingMemory: true)
        #expect(without.rosetta == nil)

        let suspended = try await linux("suspended", rosetta: false)
        var saved = UpdateWorld.suspension
        saved.rosetta = true
        await world.store.suspend(suspended.id, saved)
        let fromSuspension = try await world.supervisor.createSnapshot(
            of: "suspended", named: "saved", includingMemory: true)
        #expect(fromSuspension.rosetta == true)
    }

    @Test func changingRosettaNeedsAStoppedLinuxMachine() async throws {
        let dev = try await linux(rosetta: false)
        _ = try await start(dev)

        await #expect(throws: ServiceError.settingNeedsStoppedMachine("dev")) {
            try await world.supervisor.change(.rosetta(true), of: "dev")
        }

        let mac = MachineConfiguration(
            name: "mac", operatingSystem: .macOS, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1920, height: 1200, scale: 2), account: GuestAccount(user: "ana"))
        try await world.store.update(mac)
        await #expect(throws: ServiceError.rosettaNotOnThisMachine(RosettaError.notOnThisMachine.description)) {
            try await world.supervisor.change(.rosetta(true), of: "mac")
        }
        #expect(try await info("mac").rosetta == nil, "only a Linux machine has the line")
    }

    // The guest's answer stays with the run; a new run waits for its own.
    @Test func infoSaysRosettaInEachState() async throws {
        let dev = try await linux()
        #expect(try await info("dev").rosetta == RosettaStatus(on: true, availability: .installed))

        _ = try await start(dev)
        try await world.supervisor.record(.rosettaNotRegistered(reason: "no virtiofs"), for: dev.id)
        #expect(try await info("dev").rosetta?.guest == .failed(reason: "no virtiofs"))
        try await world.supervisor.record(.rosettaRegistered(byGuest: false), for: dev.id)
        #expect(
            try await info("dev").rosetta
                == RosettaStatus(
                    on: true, availability: .installed, inThisRun: true, guest: .registered(byGuest: false)))

        try await world.supervisor.report(.stopped, detail: nil, for: dev.id)
        answer(.notSupported)
        #expect(try await info("dev").rosetta == RosettaStatus(on: true, availability: .notSupported))
        answer(.installed)
        _ = try await world.supervisor.startMachine(named: "dev")
        _ = try await checkIn(dev, worker: 8)
        #expect(try await info("dev").rosetta?.guest == nil)

        // Suspended, it says what the resume has: the share its memory was saved with.
        try await world.supervisor.report(.stopped, detail: nil, for: dev.id)
        var saved = UpdateWorld.suspension
        saved.rosetta = true
        await world.store.suspend(dev.id, saved)
        answer(.notInstalled)
        #expect(try await info("dev").rosetta == RosettaStatus(on: true, availability: .notInstalled, saved: true))
        await world.store.suspend(dev.id, UpdateWorld.suspension)
        answer(.installed)
        #expect(try await info("dev").rosetta == RosettaStatus(on: true, availability: .installed, saved: false))
    }
}
