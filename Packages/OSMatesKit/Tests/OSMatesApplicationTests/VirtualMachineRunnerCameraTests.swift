import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// An engine machine's camera goes to the machine at once, an agent's lease holds it apart from the settings, and what
// it settles in reaches the window and the events (ADR-0198).
extension VirtualMachineRunnerTests {
    @Test(.timeLimit(.minutes(1))) func appliesTheCameraThroughTheMachine() async throws {
        let (runner, machine, run, _) = try await engineMachine()
        #expect(machine.cameraSettings.isEmpty, "the machine was made with its spec's")

        try await runner.apply(.cameraDevice("FaceTime HD Camera"))
        try await runner.apply(.camera(true))

        #expect(
            machine.cameraSettings == [
                CameraSettings(on: false, device: "FaceTime HD Camera"),
                CameraSettings(on: true, device: "FaceTime HD Camera"),
            ])
        #expect(await runner.cameraStatus()?.settings.on == true)
        _ = try await runner.beginControl(ControlState(Self.lease))
        #expect(machine.agentDrives.last == true)
        #expect(await runner.cameraStatus()?.state == .heldForAgent)
        #expect(machine.cameraSettings.count == 2, "a lease leaves the settings as they are")
        machine.finish(with: .stopped)
        await run.value
    }

    // The window gets each settled report; the events get the states past the first idle.
    @Test(.timeLimit(.minutes(1))) func publishesTheCameraAndRecordsItsStates() async throws {
        let (runner, machine, run, coordinator) = try await engineMachine()
        var reports = await runner.reports().makeAsyncIterator()
        _ = await reports.next()
        let idle = CameraReport(settings: CameraSettings(on: true), state: .idle, access: .granted)
        machine.emit(.camera(idle))
        #expect(await reports.next()?.camera == idle)
        let live = CameraReport(
            settings: CameraSettings(on: true), state: .live, access: .granted, device: "FaceTime HD Camera")
        machine.emit(.camera(live))
        #expect(await reports.next()?.camera == live)
        machine.emit(.camera(CameraReport(settings: CameraSettings(on: true), state: .denied, access: .denied)))
        machine.finish(with: .stopped)
        await run.value
        let recorded = coordinator.events
        #expect(recorded.contains(.camera(.live)) && recorded.contains(.camera(.denied)))
        #expect(!recorded.contains(.camera(.idle)))
    }

    @Test(.timeLimit(.minutes(1))) func aMachineOnVirtualizationHasNoCamera() async throws {
        let (runner, machine, run, _) = try await runningMachine()
        await #expect(throws: (any Error).self) { try await runner.apply(.camera(true)) }
        #expect(machine.cameraSettings.isEmpty)
        #expect(await runner.cameraStatus() == nil)
        machine.finish(with: .stopped)
        await run.value
    }
}

// The camera is the person's setting: an agent's gate refuses every change of it, and learns no Mac camera
// (ADR-0198).
extension AgentGateTests {
    @Test func anAgentCannotTurnTheCameraOn() async throws {
        let gate = world.gate(try await world.session())
        for change in [MachineSettingChange.camera(true), .cameraDevice("FaceTime HD Camera")] {
            do {
                _ = try await gate.change(change, of: "dev")
                Issue.record("The agent changed \(change).")
            } catch ServiceError.notPermitted(let denial) {
                #expect(denial.reason == .personOnly, "\(denial)")
            }
        }
    }

    // A Continuity Camera's name holds the person's iPhone's name.
    @Test func anAgentLearnsNoMacCamera() async throws {
        var machine = try await windowsMachine(sound: .standard)
        machine.camera = CameraSettings(on: true, device: "Alice’s iPhone Camera")
        try await world.store.update(machine)
        try await world.grant([.observe], on: .machine("dev"))
        #expect(try await world.supervisor.info(of: "dev").configuration?.camera?.device == "Alice’s iPhone Camera")
        let gate = world.gate(try await world.session())

        let info = try await gate.info(of: "dev")
        let listing = try await gate.library(includingSpace: false)

        #expect(info.camera?.settings.on == true && info.configuration?.camera?.on == true)
        for encoded in [try JSONEncoder().encode(info), try JSONEncoder().encode(listing)] {
            #expect(!String(decoding: encoded, as: UTF8.self).contains("iPhone"))
        }
    }
}
