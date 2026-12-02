import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// An engine machine's mute and microphone go to the machine, and whether an agent drives apart from them; what it
// settles in reaches the window and the events (ADR-0099). A macOS machine on Virtualization.framework keeps them for
// its next start (ADR-0144).
extension VirtualMachineRunnerTests {
    func engineMachine() async throws -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>, FakeWorkerCoordinator) {
        var spec = spec
        spec.boot = .firmware(
            FirmwareBoot(
                code: URL(filePath: "/firmware/code.fd"), variables: URL(filePath: "/machine/nvram.bin"),
                processor: .standard))
        spec.guestSystem = .windows
        spec.sound = .quiet
        return try await runningMachine(spec)
    }

    @Test(.timeLimit(.minutes(1))) func appliesMuteAndMicrophoneThroughTheMachine() async throws {
        let (runner, machine, run, _) = try await engineMachine()
        #expect(machine.soundSettings.isEmpty, "the machine was made with its spec's")

        try await runner.apply(.mute(false))
        try await runner.apply(.microphone(true))

        #expect(machine.soundSettings == [.standard, SoundSettings(muted: false, microphone: true)])
        #expect(machine.agentDrives == [false])
        #expect(await runner.soundStatus()?.settings == SoundSettings(muted: false, microphone: true))
        machine.finish(with: .stopped)
        await run.value
    }

    // An agent's lease keeps the guest from the Mac's microphone until the person takes control.
    @Test(.timeLimit(.minutes(1))) func tellsTheMachineWhileAnAgentDrives() async throws {
        let (runner, machine, run, _) = try await engineMachine()
        _ = try await runner.beginControl(ControlState(Self.lease))
        #expect(machine.agentDrives.last == true)
        try await runner.apply(.microphone(true))
        #expect(machine.soundSettings.last?.microphone == true)
        #expect(machine.agentDrives.last == true, "a setting leaves the lease as it is")
        var paused = Self.lease
        paused.pausedSince = Date(timeIntervalSince1970: 2_000_000_100)
        try await runner.showControl(ControlState(paused))
        #expect(machine.agentDrives == [false, true, false])
        #expect(machine.soundSettings.count == 1, "a lease leaves the settings as they are")
        machine.finish(with: .stopped)
        await run.value
    }

    // A lease shown at check-in reaches the machine before a restored guest runs, so that a guest saved while it
    // recorded never gets the Mac's microphone or a question of macOS while an agent drives.
    @Test(.timeLimit(.minutes(1))) func tellsTheMachineOfALeaseBeforeARestoredGuestRuns() async throws {
        var spec = spec
        spec.boot = .firmware(
            FirmwareBoot(
                code: URL(filePath: "/firmware/code.fd"), variables: URL(filePath: "/machine/nvram.bin"),
                processor: .standard))
        spec.guestSystem = .windows
        spec.sound = SoundSettings(muted: true, microphone: true)
        spec.savedState = .snapshot(URL(filePath: "/tmp/snapshot", directoryHint: .isDirectory))
        spec.savedNetworkPath = .direct
        let assignment = MachineAssignment(spec: spec, control: Self.lease)
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        let runner = makeRunner(coordinator)
        _ = try await runner.checkIn()
        let run = Task { await runner.run(assignment) }
        try await eventually { coordinator.reportedStates == [.running] }
        let machine = try #require(engine.machines.first)
        let steps = machine.steps
        let told = try #require(steps.firstIndex(of: "agent drives true"))
        let restored = try #require(steps.firstIndex(of: "restore"))
        #expect(told < restored)
        machine.finish(with: .stopped)
        await run.value
    }

    // The window gets the settled report; the events get the microphone's states past the first idle, and problems.
    @Test(.timeLimit(.minutes(1))) func publishesSettledSoundAndRecordsTheMicrophone() async throws {
        let (runner, machine, run, coordinator) = try await engineMachine()
        var reports = await runner.reports().makeAsyncIterator()
        _ = await reports.next()
        let idle = SoundReport(settings: SoundSettings(muted: true, microphone: true), microphone: .idle)
        machine.emit(.sound(idle))
        #expect(await reports.next()?.sound == idle)
        var live = idle
        live.microphone = .live
        live.input = "Microphone"
        machine.emit(.sound(live))
        #expect(await reports.next()?.sound == live)
        machine.emit(.soundUnavailable("the Mac has no output device"))
        machine.finish(with: .stopped)
        await run.value
        let recorded = coordinator.events
        #expect(recorded.contains(.microphone(.live)))
        #expect(!recorded.contains(.microphone(.idle)))
        #expect(recorded.contains(.soundUnavailable(reason: "the Mac has no output device")))
    }

    // A macOS run's streams hold for the run, and the machine shows whether an agent drives (ADR-0144 point 9).
    @Test(.timeLimit(.minutes(1))) func tellsAMacOSMachineOnVirtualizationWhetherAnAgentDrives() async throws {
        var spec = spec
        spec.boot = .macOS(MacOSBoot(hardwareModel: URL(filePath: "/hw"), auxiliaryStorage: URL(filePath: "/aux")))
        spec.display = DisplaySpec(width: 1920, height: 1200)
        spec.sound = SoundSettings(muted: false, microphone: true)
        spec.frameworkSound = FrameworkSound(plays: true, records: false)
        let (runner, machine, run, _) = try await runningMachine(spec)
        #expect(machine.agentDrives == [false])

        _ = try await runner.beginControl(ControlState(Self.lease))

        #expect(machine.agentDrives == [false, true])
        #expect(await runner.soundStatus()?.microphone == .heldForAgent)
        try await runner.apply(.mute(true))
        #expect(
            await runner.soundStatus()?.thisRun == FrameworkSound(plays: true, records: false, source: false),
            "a setting leaves the run's streams")
        machine.finish(with: .stopped)
        await run.value
    }

    // A run that records from its start is news, unlike an engine machine's first idle.
    @Test(.timeLimit(.minutes(1))) func aConnectedMicrophoneAtTheStartIsRecorded() async throws {
        let (_, machine, run, coordinator) = try await engineMachine()
        let connected = SoundReport(
            settings: SoundSettings(muted: false, microphone: true),
            thisRun: FrameworkSound(plays: true, records: true),
            microphone: .connected)
        machine.emit(.sound(connected))
        machine.finish(with: .stopped)
        await run.value

        #expect(coordinator.events.contains(.microphone(.connected)))
    }

    @Test(.timeLimit(.minutes(1))) func aLinuxMachineOnVirtualizationHasNoSound() async throws {
        let (runner, machine, run, _) = try await runningMachine()
        #expect(machine.soundSettings.isEmpty)
        #expect(await runner.soundStatus() == nil)
        machine.finish(with: .stopped)
        await run.value
    }
}
