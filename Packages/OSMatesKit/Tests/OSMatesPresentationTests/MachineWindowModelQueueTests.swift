import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0104: the machine's window starts its stopped macOS machine once one of the two that run stops, or ends the
// wait with Cancel Start or with why its turn failed; a start from the disk discards the memory first.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct MachineWindowModelQueueTests {
    let launcher = FakeWorkerLauncher()
    let store = FakeMachineStore()
    let control = FakeMachineControl(display: DisplaySpec(width: 1280, height: 800))
    let engine = FakeEngine()
    let supervisor: VirtualMachineSupervisor

    init() {
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: .fake(store: store),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(workerExit: .milliseconds(500)))
    }

    func until(_ condition: @MainActor () async throws -> Bool) async throws {
        for _ in 0..<300 where !(try await condition()) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    func macOS(_ name: String) async throws -> MachineConfiguration {
        let machine = MachineConfiguration(
            name: name, operatingSystem: .macOS, cpuCount: 2, memorySize: 4 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1280, height: 800), account: GuestAccount(user: "ana"))
        try await store.update(machine)
        return machine
    }

    func run(_ machine: MachineConfiguration, worker: Int32) async throws {
        _ = try await supervisor.startMachine(named: machine.name)
        _ = try await supervisor.checkIn(machine.id, worker: worker, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
    }

    func launches(of machine: MachineConfiguration) -> Int {
        launcher.launched.filter { $0 == machine.id }.count
    }

    // mac3 ran in worker 7, whose window stays after its stop; with `twoRun`, mac1 and mac2 run then.
    func stoppedWindow(twoRun: Bool = true) async throws
        -> (model: MachineWindowModel, mac3: MachineConfiguration, mac1: MachineConfiguration)
    {
        let mac3 = try await macOS("mac3")
        try await run(mac3, worker: 7)
        let spec = VirtualMachineSpec(
            id: mac3.id, name: "mac3", cpuCount: 2, memorySize: 4 << 30,
            boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/mac3/nvram.bin"))),
            display: DisplaySpec(width: 1280, height: 800), guestSystem: .linux)
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 7, coordinator: FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec)),
            engine: engine, hostNetwork: FakeHostNetwork(), guestAgents: .success(FakeGuestAgent.packages))
        // A wait in line resets the start's limit, so only an end that is noticed returns within the suite's.
        let model = MachineWindowModel(
            spec: spec, runner: runner, service: supervisor, worker: 7,
            timing: MachineWindowModel.Timing(eventWait: .milliseconds(100), startWait: .seconds(40)))
        Task { await model.follow() }
        let running = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await until { model.report.state == .running }
        try #require(engine.machines.first).finish(with: .stopped)
        await running.value
        try await supervisor.report(.stopped, detail: nil, for: mac3.id)
        let mac1 = try await macOS("mac1")
        if twoRun {
            try await run(mac1, worker: 8)
            try await run(try await macOS("mac2"), worker: 9)
        }
        return (model, mac3, mac1)
    }

    @Test func waitToStartRunsTheMachineOnceOneOfTheTwoStops() async throws {
        let (model, mac3, mac1) = try await stoppedWindow()

        let start = Task {
            try await model.perform(.start(machine: "mac3", withoutNetwork: false, queue: true), forThePerson: true)
        }
        try await until { model.startWait != nil }
        #expect(model.startWait?.running == ["mac1", "mac2"])
        #expect(launches(of: mac3) == 1, "no launch while it waits")

        try await supervisor.report(.stopped, detail: nil, for: mac1.id)
        try await until { launches(of: mac3) == 2 }
        _ = try await supervisor.checkIn(mac3.id, worker: 42, control: control)
        try await supervisor.report(.running, detail: nil, for: mac3.id)

        #expect(try await start.value == 42)
        #expect(model.startWait == nil && !model.isStarting)
    }

    // The record of the stopped run keeps this window's worker, which ends the wait all the same.
    @Test func cancelStartEndsTheWaitWithoutALaunch() async throws {
        let (model, mac3, _) = try await stoppedWindow()
        let start = Task { try await model.start(forThePerson: true, queue: true) }
        try await until { model.startWait != nil }

        try await model.cancelStart()

        await #expect(throws: CancellationError.self) { try await start.value }
        #expect(launches(of: mac3) == 1)
        #expect(!model.isStarting && model.startWait == nil)
    }

    @Test func aTurnThatFailsSaysWhyInTheWindow() async throws {
        let (model, mac3, mac1) = try await stoppedWindow()
        let start = Task { try await model.start(forThePerson: true, queue: true) }
        try await until { model.startWait != nil }
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 1 << 30, free: 1 << 30))

        try await supervisor.report(.stopped, detail: nil, for: mac1.id)

        do {
            _ = try await start.value
            Issue.record("the start ran")
        } catch let failure as ServiceFailure {
            #expect(failure.explanation.code == "insufficientSpace")
        }
        #expect(launches(of: mac3) == 1)
    }

    @Test func startFromDiskDiscardsTheSavedMemoryThenStarts() async throws {
        let (model, mac3, _) = try await stoppedWindow(twoRun: false)
        await store.suspend(
            mac3.id, Suspension(savedAt: .now, hostBuild: nil, bytes: 1 << 30, flushed: true, networkPath: .direct))

        let start = Task { try await model.perform(.startFromDisk(machine: "mac3"), forThePerson: true) }
        try await until { launches(of: mac3) == 2 }
        #expect(await store.suspensions[mac3.id] == nil)
        _ = try await supervisor.checkIn(mac3.id, worker: 42, control: control)
        try await supervisor.report(.running, detail: nil, for: mac3.id)

        #expect(try await start.value == 42)
    }
}
