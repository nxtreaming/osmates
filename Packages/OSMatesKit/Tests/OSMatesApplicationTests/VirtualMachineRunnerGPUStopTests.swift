import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// A Windows guest's GPU with 3D acceleration saves only stopped: the agent stops it before a suspend or a snapshot with
// memory, a snapshot and a failed suspend start it again, and a restored run starts it at its agent's hand-out
// (ADR-0248).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineRunnerGPUStopTests {
    let engine = FakeEngine()
    let suspensions = FakeSuspensionStore()
    let place = SuspensionFiles(url: URL(filePath: "/machines/win.osmate/suspended", directoryHint: .isDirectory))
    static let gpu = GuestDeviceDriver(
        instance: "PCI\\VEN_1AF4&DEV_1050&SUBSYS_11011AF4&REV_02\\3&11583659&0&18", present: true, inf: "oem3.inf",
        version: "100.6.101.58000")
    static let stop = "stop \(WindowsGraphicsDriver.acceleratedGPUID)"
    static let start = "start \(WindowsGraphicsDriver.acceleratedGPUID)"

    var spec: VirtualMachineSpec {
        var spec = Fixtures.spec(name: "win")
        spec.suspension = place.url
        return spec
    }

    init() {
        engine.memorySaving = .whileGuestStopsGPU
    }

    func running(
        _ spec: VirtualMachineSpec? = nil, agent: Bool = true,
        before start: @escaping @Sendable (FakeGuestAgent) -> Void = { _ in }
    ) async throws -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>, FakeWorkerCoordinator) {
        let spec = spec ?? self.spec
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            retryDelays: [.milliseconds(1)],
            timing: VirtualMachineRunner.Timing(
                guestAgentWait: .seconds(10), heartbeatInterval: .milliseconds(20),
                heartbeatTimeout: .milliseconds(200), agentLostAfter: .milliseconds(100),
                unresponsiveAfter: .milliseconds(200), snapshotShownAfter: .seconds(30), snapshotWait: .seconds(1),
                suspendFlush: .milliseconds(300)),
            guestAgents: .success(FakeGuestAgent.packages), workerLog: { "worker log" }, suspensions: suspensions)
        engine.prepareGuest = { guest in
            guest.devices = [Self.gpu]
            start(guest)
        }
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }
        let machine = try #require(engine.machines.last)
        if agent {
            try await eventually { await runner.agentStatus().guest != nil }
        }
        return (runner, machine, run, coordinator)
    }

    @Test func stopsTheGPUBeforeASuspendsSave() async throws {
        let (runner, machine, run, coordinator) = try await running()

        _ = try await runner.suspend(keepingWindow: false)
        await run.value

        #expect(machine.guest.deviceChanges == [Self.stop], "the machine ends suspended, its GPU stopped")
        #expect(machine.suspends == [place.staged.url])
        #expect(coordinator.reportedStates.last == .suspended)
    }

    @Test func startsTheGPUAgainAfterASuspendThatFailed() async throws {
        let (runner, machine, run, coordinator) = try await running()
        machine.suspendFailure = FakeMachineError.cannotRequestStop

        await #expect(throws: ServiceError.self) { _ = try await runner.suspend(keepingWindow: false) }

        #expect(machine.guest.deviceChanges == [Self.stop, Self.start])
        #expect(coordinator.reportedStates.last == .running)
        #expect(machine.guest.devices.first?.problem == nil)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func startsTheGPUAgainAfterASnapshotsSave() async throws {
        let (runner, machine, run, _) = try await running()
        let folder = URL(filePath: "/machines/win.osmate/snapshots/1", directoryHint: .isDirectory)

        _ = try await runner.snapshot(into: folder, includingMemory: true)
        _ = try await runner.snapshot(into: folder, includingMemory: false)

        #expect(machine.guest.deviceChanges == [Self.stop, Self.start], "a snapshot of the disks alone leaves it")
        #expect(machine.snapshots.map(\.includingMemory) == [true, false])
        machine.finish(with: .stopped)
        await run.value
    }

    // The refusal is the host's words; the guest's stay in the log.
    @Test func refusesTheSaveWhenTheAgentDoesNotStopTheGPU() async throws {
        let (runner, machine, run, coordinator) = try await running()
        machine.guest.failDeviceStop(with: .guestRequestFailed("CM_Disable_DevNode vetoed by dwm.exe"))
        let folder = URL(filePath: "/machines/win.osmate/snapshots/1", directoryHint: .isDirectory)

        let refusal = SavedMemoryRefusal.gpuNotStopped("Windows did not stop it")
        await #expect(throws: ServiceError.memoryNotSaved("win", reason: "\(refusal)")) {
            _ = try await runner.snapshot(into: folder, includingMemory: true)
        }
        await #expect(throws: ServiceError.cannotSuspend("win", reason: refusal.description)) {
            _ = try await runner.suspend(keepingWindow: false)
        }

        #expect(machine.snapshots.isEmpty && machine.suspends.isEmpty)
        #expect(machine.guest.deviceChanges == [Self.stop, Self.stop])
        #expect(coordinator.reportedStates.last == .running)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func refusesWithoutAnAgentToStopTheGPU() async throws {
        let (runner, machine, run, _) = try await running(agent: false) { $0.isReachable = false }

        #expect(await runner.suspendRefusal() == .memoryRefused(.gpuWithoutAgent))
        #expect(machine.guest.deviceChanges.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func startsARestoredMachinesGPUAtTheHandOut() async throws {
        var spec = spec
        spec.savedState = .suspension
        suspensions.place(
            place, holds: Suspension(savedAt: .now, hostBuild: nil, bytes: 1, flushed: true, networkPath: .direct))
        let (_, machine, run, _) = try await running(spec) { $0.devices[0].problem = 22 }

        try await eventually { machine.guest.deviceChanges == [Self.start] }
        #expect(machine.guest.devices.first?.problem == nil)
        machine.finish(with: .stopped)
        await run.value
    }

    // Saving its memory stops the GPU, which an automatic snapshot does not do to the person's programs.
    @Test func aWindowsMachineWith3DSavesMemoryWithItsGPUStopped() {
        func machine(_ system: GuestOperatingSystem, display: DisplaySpec? = DisplaySpec(width: 1280, height: 800))
            -> MachineConfiguration
        {
            MachineConfiguration(
                name: "m", operatingSystem: system, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
                network: nil, display: display, account: GuestAccount(user: "me"))
        }
        var windows = machine(.windows)
        #expect(windows.engine == .hypervisor && windows.savesMemoryWithGPUStopped, "3D is on by default")
        windows.acceleratedGraphics = false
        #expect(!windows.savesMemoryWithGPUStopped)
        #expect(!machine(.windows, display: nil).savesMemoryWithGPUStopped)
        var linux = machine(.linux)
        linux.acceleratedGraphics = true
        #expect(linux.hasAcceleratedGraphics && !linux.savesMemoryWithGPUStopped, "Linux saves none with 3D")
    }
}
