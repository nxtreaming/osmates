import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// The window's Shut Down and Force Stop of a throwaway clone with a workspace go through osmatesd, whose stop takes the
// diff first or keeps the clone (ADR-0082 point 11).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct MachineWindowModelWorkspaceTests {
    let launcher = FakeWorkerLauncher()
    let control = FakeMachineControl(display: DisplaySpec(width: 1280, height: 800))
    let store = FakeMachineStore()
    let engine = FakeEngine()
    let supervisor: VirtualMachineSupervisor

    init() {
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: .fake(store: store),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1")
    }

    func until(_ condition: @MainActor () async throws -> Bool) async throws {
        for _ in 0..<300 where !(try await condition()) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    // A library machine osmatesd runs in worker 7, and the window this worker shows of it.
    func window(sandbox: Bool) async throws
        -> (model: MachineWindowModel, machine: FakeMachine, id: VirtualMachineID, run: Task<Void, Never>)
    {
        var request = MachineRequest(
            name: "sbx", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)
        request.display = DisplaySpec(width: 1280, height: 800)
        var configuration = try await supervisor.createMachine(request)
        if sandbox {
            configuration.isEphemeral = true
            configuration.workspace = WorkspaceRecord(
                folder: "/Users/dat/app", guestPath: "/home/dat/app", isGitWorkTree: false, files: 1, bytes: 1)
            try await store.update(configuration)
        }
        _ = try await supervisor.startMachine(named: "sbx")
        _ = try await supervisor.checkIn(configuration.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: configuration.id)
        let spec = VirtualMachineSpec(
            id: configuration.id, name: "sbx", cpuCount: 2, memorySize: 2 << 30,
            boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/sbx/nvram.bin"))),
            display: DisplaySpec(width: 1280, height: 800), guestSystem: .linux)
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 7, coordinator: FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec)),
            engine: engine, hostNetwork: FakeHostNetwork(), guestAgents: .success(FakeGuestAgent.packages))
        let model = MachineWindowModel(spec: spec, runner: runner, service: supervisor, worker: 7)
        Task { await model.follow() }
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await until { model.report.state == .running }
        return (model, try #require(engine.machines.first), configuration.id, run)
    }

    @Test func aSandboxWithAWorkspaceShutsDownThroughOsmatesd() async throws {
        let (model, machine, _, run) = try await window(sandbox: true)
        try await model.shutDown()
        #expect(launcher.terminated == [7], "osmatesd's stop ends the worker, its diff taken first")
        #expect(machine.stopRequests == 0, "the window pressed no power button of its own")
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aForcedStopOfASandboxKeepsItForAForcedStop() async throws {
        let (model, machine, id, run) = try await window(sandbox: true)
        await model.forceStop()
        #expect(control.powerOffCount == 1, "osmatesd's forced stop")
        #expect(machine.stops == 0, "not the window's own")
        machine.finish(with: .stopped)
        await run.value
        try await supervisor.report(.stopped, detail: nil, for: id)
        try await until { await store.configurations[id]?.workspace?.outstanding != nil }
        #expect(await store.configurations[id]?.workspace?.outstanding == "it was turned off by a forced stop")
    }

    @Test func anotherMachineShutsDownInItsWorker() async throws {
        let (model, machine, _, run) = try await window(sandbox: false)
        try await model.shutDown()
        #expect(launcher.terminated.isEmpty && machine.stopRequests == 1)
        machine.finish(with: .stopped)
        await run.value
    }
}
