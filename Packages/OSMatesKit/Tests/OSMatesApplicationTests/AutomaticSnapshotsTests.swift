import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// Snapshots on a running machine's schedule, counted from the newest scheduled one (ADR-0079).
@Suite(.timeLimit(.minutes(1))) struct AutomaticSnapshotsTests {
    let launcher = FakeWorkerLauncher()
    let store = FakeMachineStore()
    let control = FakeMachineControl()
    let library: MachineLibrary
    let supervisor: VirtualMachineSupervisor
    let automatic: AutomaticSnapshots

    init() {
        library = .fake(store: store)
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(),
            processIdentifier: 1, version: "1", timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(10)))
        automatic = AutomaticSnapshots(supervisor: supervisor, library: library)
    }

    func machine(schedule: SnapshotSchedule, memory: Bool = false) async throws -> MachineConfiguration {
        let machine = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        var policy = SnapshotPolicy.standard
        policy.schedule = schedule
        policy.includesMemory = memory
        _ = try await supervisor.change(.snapshotPolicy(SnapshotPolicyEdit(policy)), of: "dev")
        return machine
    }

    func run(_ machine: MachineConfiguration) async throws {
        _ = try await supervisor.startMachine(named: machine.name)
        _ = try await supervisor.checkIn(machine.id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
    }

    func scheduled() async throws -> [SnapshotRecord] {
        try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).map(\.record).filter {
            $0.origin.kind == .schedule
        }
    }

    @Test func takesScheduledSnapshotsWhileRunning() async throws {
        let machine = try await machine(schedule: .hourly)
        try await run(machine)
        let start = Date.now

        await automatic.check(now: start)
        #expect(try await scheduled().isEmpty, "an hour counts from the machine's start")
        await automatic.check(now: start + 3600)
        let first = try #require(try await scheduled().first)
        #expect(first.name == "Hourly snapshot")
        await automatic.check(now: first.createdAt + 3000)
        #expect(try await scheduled().count == 1, "then from the newest scheduled snapshot")
        await automatic.check(now: first.createdAt + 3600)
        #expect(try await scheduled().count == 2)
    }

    @Test func skipsStartingStoppingAndPausedMachines() async throws {
        let machine = try await machine(schedule: .hourly)
        _ = try await supervisor.startMachine(named: "dev")
        await automatic.check(now: .now)
        await automatic.check(now: .now + 7200)
        #expect(try await scheduled().isEmpty, "starting")

        _ = try await supervisor.checkIn(machine.id, worker: 9, control: control)
        try await supervisor.report(.paused, detail: "paused", pauseReason: .person, for: machine.id)
        await automatic.check(now: .now + 14_400)
        #expect(try await scheduled().isEmpty, "paused")

        try await supervisor.report(.stopping, detail: nil, for: machine.id)
        await automatic.check(now: .now + 28_800)
        #expect(try await scheduled().isEmpty, "stopping")
    }

    @Test func takesADiskSnapshotWhenTheMemorySnapshotFails() async throws {
        let machine = try await machine(schedule: .daily, memory: true)
        try await run(machine)
        let start = Date.now
        await automatic.check(now: start)
        control.memorySnapshotRefusal = .insufficientSpace(
            needed: 3 << 30, available: 1 << 30, volume: "Data", purpose: .memory)

        await automatic.check(now: start + 86_400)

        let taken = try await scheduled()
        #expect(taken.count == 1 && taken.first?.includesMemory == false)
    }

    // ADR-0079 point 13: the refusal's reason is an event, and the disks are saved.
    @Test func saysWhyAScheduledSnapshotHoldsTheDisksOnly() async throws {
        let machine = try await machine(schedule: .daily, memory: true)
        try await run(machine)
        let start = Date.now
        await automatic.check(now: start)
        let reason = "\(SavedMemoryRefusal.notToldByAgent)"
        control.memorySnapshotRefusal = .memoryNotSaved("dev", reason: reason)

        await automatic.check(now: start + 86_400)

        let taken = try await scheduled()
        #expect(taken.count == 1 && taken.first?.includesMemory == false)
        let events = try await supervisor.events(after: nil, of: "dev", waiting: .zero).map(\.kind)
        #expect(events.contains(.automaticSnapshotWithoutMemory(reason: reason)))
        #expect(!events.contains { if case .automaticSnapshotFailed = $0 { true } else { false } })
    }

    @Test func reportsAFailureAsAnEvent() async throws {
        let machine = try await machine(schedule: .hourly)
        try await run(machine)
        let start = Date.now
        await automatic.check(now: start)
        control.snapshotRefusal = .snapshotFailed("the guest did not answer")

        await automatic.check(now: start + 3600)

        let events = try await supervisor.events(after: nil, of: "dev", waiting: .zero).map(\.kind)
        #expect(events.contains { if case .automaticSnapshotFailed = $0 { true } else { false } })
        #expect(try await scheduled().isEmpty)
    }

    // A failure that lasts is tried again an interval later, not at every check.
    @Test func waitsAnIntervalAfterAFailure() async throws {
        let machine = try await machine(schedule: .hourly)
        try await run(machine)
        let start = Date.now
        await automatic.check(now: start)
        control.snapshotRefusal = .snapshotFailed("the guest did not answer")
        await automatic.check(now: start + 3600)
        let failures = try await failureCount()

        await automatic.check(now: start + 3660)
        #expect(try await failureCount() == failures)
        control.snapshotRefusal = nil
        await automatic.check(now: start + 3600 + 3540)
        #expect(try await scheduled().isEmpty)

        await automatic.check(now: start + 7200)
        #expect(try await scheduled().count == 1)
    }

    func failureCount() async throws -> Int {
        try await supervisor.events(after: nil, of: "dev", waiting: .zero).map(\.kind)
            .filter { if case .automaticSnapshotFailed = $0 { true } else { false } }.count
    }
}
