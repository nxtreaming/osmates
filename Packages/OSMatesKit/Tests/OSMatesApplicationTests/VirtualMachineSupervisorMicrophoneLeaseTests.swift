import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// ADR-0144 point 6: no agent drives a macOS machine whose run records the Mac's microphone, and a run launched under a
// lease never does.
extension VirtualMachineSupervisorLeaseTests {
    static let recording = SoundSettings(muted: false, microphone: true)

    func mac(in world: AgentWorld, sound: SoundSettings = recording) async throws -> MachineConfiguration {
        let machine = MachineConfiguration(
            name: "mac", operatingSystem: .macOS, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1920, height: 1200, scale: 2), account: GuestAccount(user: "ana"),
            sound: sound)
        try await world.store.update(machine)
        return machine
    }

    func startRecording(_ machine: MachineConfiguration, in world: AgentWorld) async throws -> MachineAssignment {
        _ = try await world.supervisor.startMachine(named: machine.name)
        let assignment = try await world.supervisor.checkIn(machine.id, worker: 7, control: world.control)
        try await world.supervisor.report(.running, detail: nil, for: machine.id)
        return assignment
    }

    @Test func aLeaseIsRefusedWhileTheRunRecordsTheMac() async throws {
        let mac = try await mac(in: world)
        #expect(try await startRecording(mac, in: world).spec.frameworkSound?.records == true)

        await #expect(throws: ServiceError.controlRefusedForMicrophone(machine: "mac")) {
            try await supervisor.takeControl(of: mac.id, for: holder())
        }

        #expect(try await supervisor.info(of: "mac").control == nil)
        #expect(try await sessionSnapshots(mac).isEmpty)
        let events = try await supervisor.events(after: nil, of: "mac", waiting: .zero).map(\.kind)
        #expect(!events.contains { if case .controlStarted = $0 { true } else { false } })
    }

    // A worker that rejoins with a lease of a recording run, as no osmatesd hands out, renews nothing.
    @Test func aRenewalIsRefusedToo() async throws {
        let mac = try await mac(in: world)
        let holder = holder()
        var spec = try await world.library.startSpec(for: mac)
        spec.frameworkSound = FrameworkSound(plays: true, records: true)
        _ = try await supervisor.rejoin(
            MachineAssignment(spec: spec, control: MachineLease(machine: mac.id, holder: holder, acquiredAt: .now)),
            state: .running, worker: 7, control: world.control)

        await #expect(throws: ServiceError.controlRefusedForMicrophone(machine: "mac")) {
            try await supervisor.takeControl(of: mac.id, for: holder)
        }
    }

    @Test func aLeaseIsTakenOnceThatRunEnds() async throws {
        let mac = try await mac(in: world)
        _ = try await startRecording(mac, in: world)
        await #expect(throws: ServiceError.controlRefusedForMicrophone(machine: "mac")) {
            try await supervisor.takeControl(of: mac.id, for: holder())
        }

        try await supervisor.report(.stopped, detail: nil, for: mac.id)

        let lease = try await supervisor.takeControl(of: mac.id, for: holder())
        #expect(try await supervisor.info(of: "mac").control == lease)
    }

    @Test func aLeaseOfARunWithoutTheInputIsTaken() async throws {
        let mac = try await mac(in: world, sound: .standard)
        #expect(try await startRecording(mac, in: world).spec.frameworkSound?.records == false)

        _ = try await supervisor.takeControl(of: mac.id, for: holder())

        #expect(try await supervisor.info(of: "mac").control != nil)
    }

    // A suspension resumes with the source it was saved with, so its machine takes no lease either (ADR-0144 point 8).
    @Test func aSuspendedRecordingRunTakesNoLease() async throws {
        let mac = try await mac(in: world, sound: .quiet)
        await world.store.suspend(
            mac.id,
            Suspension(
                savedAt: .now, hostBuild: nil, bytes: 1 << 30, flushed: true,
                frameworkSound: FrameworkSound(plays: false, records: true), networkPath: .direct))

        await #expect(throws: ServiceError.controlRefusedForMicrophone(machine: "mac")) {
            try await supervisor.takeControl(of: mac.id, for: holder())
        }

        await world.store.suspend(
            mac.id,
            Suspension(
                savedAt: .now, hostBuild: nil, bytes: 1 << 30, flushed: true,
                frameworkSound: FrameworkSound(plays: true, records: false), networkPath: .direct))
        _ = try await supervisor.takeControl(of: mac.id, for: holder(), takingSnapshot: false)
    }

    // The launch decides after its own last wait, so a lease taken while it waits counts, and the run has no source.
    // The start passes the gate first, then the launch: the hold takes the launch's check.
    @Test func aLeaseTakenWhileTheLaunchWaitsLeavesTheInputOut() async throws {
        let hold = LaunchHold()
        let world = AgentWorld(
            gate: UpdateGate(check: {
                await hold.pass()
                return false
            }))
        let mac = try await mac(in: world)
        world.processes.run(500, startedAt: Date(timeIntervalSince1970: 500), parent: 1)
        let holder = LeaseHolder(
            session: .process(try #require(world.processes.owner(500))), clientKey: "claude", name: "claude",
            displayName: "“claude”")
        await hold.close(atCheck: 2)
        let start = Task { try await world.supervisor.startMachine(named: "mac") }
        try await eventually(timeout: .seconds(10)) { await hold.waiting > 0 }

        _ = try await world.supervisor.takeControl(of: mac.id, for: holder, takingSnapshot: false)
        await hold.open()
        _ = try await start.value
        let assignment = try await world.supervisor.checkIn(mac.id, worker: 7, control: world.control)

        #expect(await hold.checks == 2, "the start's check, then the launch's")
        #expect(assignment.spec.frameworkSound == FrameworkSound(plays: true, records: false))
    }

    // A revert that restores recording memory refuses leases from its start, before the run that records exists, and
    // the run refuses them until it stops (ADR-0144 point 8).
    @Test func aLeaseIsRefusedWhileARevertRestoresRecordingMemory() async throws {
        let mac = try await mac(in: world, sound: .quiet)
        var warm = SnapshotRecord(
            name: "warm", includesMemory: true, hostBuild: "26A434", hardware: mac.hardware, networkPath: .direct)
        warm.frameworkSound = FrameworkSound(plays: true, records: true, source: true)
        warm.discController = true
        try await world.store.commitSnapshot(warm, screen: nil, of: mac.id)
        await world.store.holdReverts()
        let revert = Task { try await supervisor.revert("mac", to: "warm") }
        try await eventually(timeout: .seconds(10)) { await world.store.heldRevertCount > 0 }

        await #expect(throws: ServiceError.controlRefusedForMicrophone(machine: "mac")) {
            try await supervisor.takeControl(of: mac.id, for: holder(), takingSnapshot: false)
        }
        await world.store.releaseReverts()
        _ = try await revert.value
        let assignment = try await supervisor.checkIn(mac.id, worker: 7, control: world.control)
        try await supervisor.report(.running, detail: nil, for: mac.id)
        #expect(assignment.spec.savedState != nil && assignment.spec.frameworkSound == warm.frameworkSound)
        await #expect(throws: ServiceError.controlRefusedForMicrophone(machine: "mac")) {
            try await supervisor.takeControl(of: mac.id, for: holder(), takingSnapshot: false)
        }

        try await supervisor.report(.stopped, detail: nil, for: mac.id)
        _ = try await supervisor.takeControl(of: mac.id, for: holder(), takingSnapshot: false)
        #expect(try await supervisor.info(of: "mac").control != nil)
    }
}

// Holds the update gate's check while it is closed: the one it counts from its close, as every launch passes the gate.
actor LaunchHold {
    private var held: Int?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var checks = 0

    var waiting: Int { waiters.count }

    func close(atCheck check: Int) {
        held = check
        checks = 0
    }

    func open() {
        held = nil
        let waiters = waiters
        self.waiters = []
        for waiter in waiters {
            waiter.resume()
        }
    }

    func pass() async {
        guard let held else { return }
        checks += 1
        guard checks == held else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}
