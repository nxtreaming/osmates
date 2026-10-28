import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0099: the person's engine machines play, an agent's are muted, and the microphone is off on every new machine and
// clone.
extension MachineLibraryTests {
    @Test func makesThePersonsEngineMachinesPlayAndAnAgentsMuted() async throws {
        let (machine, _) = try await stageWindows(windowsRequest())
        #expect(machine.sound == .standard)
        var agents = windowsRequest(name: "agent-win")
        agents.creator = "claude"
        let (agentMachine, _) = try await stageWindows(agents)
        #expect(agentMachine.sound == .quiet)
        #expect(try await create(request()).sound == nil, "Virtualization.framework machines have none")
    }

    @Test func clonesTurnTheMicrophoneOffAndKeepOrMuteTheSound() async throws {
        var source = try await windowsMachine()
        source.sound = SoundSettings(muted: false, microphone: true)
        try await store.update(source)

        let persons = try await library.clone(
            source, files: nil, snapshot: nil, as: "win-copy", isEphemeral: false, owner: nil)
        #expect(persons.sound == .standard)
        let agents = try await library.clone(
            source, files: nil, snapshot: nil, as: "win-agent", isEphemeral: false, owner: nil, creator: "claude")
        #expect(agents.sound == .quiet)
        let run = try await library.clone(
            source, files: nil, snapshot: nil, as: "win-run", isEphemeral: true, owner: nil, muted: true)
        #expect(run.sound == .quiet)

        let older = try await windowsMachine("win-older")
        #expect(older.sound == nil)
        let ofOlder = try await library.clone(
            older, files: nil, snapshot: nil, as: "win-older-copy", isEphemeral: false, owner: nil)
        #expect(ofOlder.sound == .quiet, "a machine from before sound clones muted")

        let linux = try await create(request("deb"))
        let linuxClone = try await library.clone(
            linux, files: nil, snapshot: nil, as: "deb-copy", isEphemeral: false, owner: nil)
        #expect(linuxClone.sound == nil)
    }
}
