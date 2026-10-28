import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0099: mute and the microphone change at any time on the path of ADR-0079, live while the worker runs.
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

    @Test func refusesSoundOnAVirtualizationMachine() async throws {
        let supervisor = makeSupervisor()
        _ = try await libraryMachine(supervisor)
        await #expect(throws: ServiceError.soundNotOnThisMachine(SoundError.notOnThisEngine.description)) {
            _ = try await supervisor.change(.mute(true), of: "dev")
        }
        #expect(try await supervisor.info(of: "dev").sound == nil)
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
