import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0099: mute and the microphone change at any time on the path of ADR-0079, live while the worker runs; on
// Virtualization.framework from the next start (ADR-0144).
extension VirtualMachineSupervisorTests {
    @Test func recordsAStoppedMachinesSound() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        let before = try await supervisor.info(of: "win")
        #expect(before.sound?.settings == machine.sound)

        let info = try await supervisor.change(.mute(true), of: "win")

        #expect(info.configuration?.sound?.muted == true)
        #expect(info.sound?.settings.muted == true)
        #expect(control.appliedChanges.isEmpty, "no worker takes it")
    }

    @Test func appliesARunningMachinesSoundThroughItsWorker() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)

        let info = try await supervisor.change(.microphone(true), of: "win")

        #expect(control.appliedChanges.last == .microphone(true))
        #expect(info.configuration?.sound?.microphone == true)
        #expect(try await supervisor.info(of: "win").sound?.settings.microphone == true)
    }

    @Test func refusesSoundOnALinuxMachineOnVirtualization() async throws {
        let supervisor = makeSupervisor()
        _ = try await libraryMachine(supervisor)
        await #expect(throws: ServiceError.soundNotOnThisMachine(SoundError.notOnThisMachine.description)) {
            _ = try await supervisor.change(.mute(true), of: "dev")
        }
        #expect(try await supervisor.info(of: "dev").sound == nil)
    }

    // A macOS creation's install and set-up boots have the device with silent streams; the person's machine plays from
    // its first start (ADR-0144 points 1 and 3).
    @Test func anInstallationsBootsAreSilent() async throws {
        let supervisor = makeSupervisor()
        let creation = Task { try await supervisor.createMachine(Self.macOSRequest) }
        let id = try await launchedWorker()
        let install = try await supervisor.checkIn(id, worker: 9, control: control)
        try await finishInstalling(id, in: supervisor)
        let setUp = try await setUpMacOS(id, in: supervisor)
        let machine = try await creation.value

        #expect(install.spec.frameworkSound == .silent)
        #expect(setUp.spec.frameworkSound == .silent)
        #expect(machine.sound == .standard)
    }

    // Agents' clones and throwaway runs start muted, whatever the request says.
    @Test func mutesAnAgentsClone() async throws {
        let supervisor = makeSupervisor()
        _ = try await windowsMachine(supervisor)
        let clone = try await supervisor.cloneMachine(
            CloneRequest(source: "win", name: "win-sandbox", preset: .agentSandbox))
        #expect(clone.sound == .quiet)
    }
}
