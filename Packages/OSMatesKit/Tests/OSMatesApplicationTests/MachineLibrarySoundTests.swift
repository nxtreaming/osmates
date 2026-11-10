import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0099: the person's engine and macOS machines play, an agent's are muted, and the microphone is off on every new
// machine and clone (ADR-0144 point 5).
extension MachineLibraryTests {
    @Test func makesThePersonsEngineMachinesPlayAndAnAgentsMuted() async throws {
        let (machine, _) = try await stageWindows(windowsRequest())
        #expect(machine.sound == .standard)
        var agents = windowsRequest(name: "agent-win")
        agents.creator = "claude"
        let (agentMachine, _) = try await stageWindows(agents)
        #expect(agentMachine.sound == .quiet)
        #expect(try await create(request()).sound == nil, "Linux on Virtualization.framework has none")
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

    @Test func aPersonsMacOSMachinePlaysWithTheMicrophoneOff() async throws {
        let (machine, install) = try await stageMacOS(macOSRequest())

        #expect(machine.sound == .standard)
        #expect(install.sound == .standard, "the install's spec carries it; osmatesd keeps its streams silent")
    }

    @Test func anAgentsMacOSMachineIsMuted() async throws {
        var request = macOSRequest()
        request.creator = "identifier \"com.anthropic.claude-code\""

        let (machine, _) = try await stageMacOS(request)

        #expect(machine.sound == .quiet)
    }

    @Test func anAgentsMacOSCloneIsMuted() async throws {
        let (source, _) = try await stageMacOS(macOSRequest())
        try await library.commitStaged(source)
        try await library.record(.microphone(true), for: source)

        let clone = try await library.clone(
            try await library.machine(named: "mac"), files: nil, snapshot: nil, as: "agents", isEphemeral: false,
            owner: nil, creator: "identifier \"com.anthropic.claude-code\"")

        #expect(clone.sound == .quiet)
    }

    @Test(arguments: [false, true])
    func aPersonsMacOSCloneKeepsItsSourcesMuteWithTheMicrophoneOff(muted: Bool) async throws {
        let (source, _) = try await stageMacOS(macOSRequest())
        try await library.commitStaged(source)
        try await library.record(.mute(muted), for: source)
        try await library.record(.microphone(true), for: try await library.machine(named: "mac"))

        let clone = try await library.clone(
            try await library.machine(named: "mac"), files: nil, snapshot: nil, as: "copy", isEphemeral: false,
            owner: nil)

        #expect(clone.sound == SoundSettings(muted: muted, microphone: false))
    }

    @Test func aLinuxMachineOnVirtualizationHasNoSound() async throws {
        let linux = try await create(request())
        let clone = try await library.clone(
            linux, files: nil, snapshot: nil, as: "copy", isEphemeral: false, owner: nil)

        #expect(linux.sound == nil && clone.sound == nil)
    }

    // The Debian desktop and Omarchy load virtio_snd, so they play from their creation; its boots carry the device
    // with silent streams (ADR-0144 point 10).
    @Test func aPersonsLinuxDesktopPlaysWithTheMicrophoneOff() async throws {
        let (_, desktop, setUp) = try await stageDesktop()
        #expect(desktop.sound == .standard && desktop.takesSound)
        #expect(setUp.sound == .standard && setUp.takesSound, "osmatesd keeps the set-up's streams silent")

        let (_, omarchy, install) = try await stageOmarchy()
        #expect(omarchy.sound == .standard && install.takesSound)
    }

    @Test func anAgentsLinuxDesktopIsMutedAndItsClonesKeepTheDevice() async throws {
        var request = request("agent-desk", image: "debian-13-desktop")
        request.display = DisplaySpec(width: 1280, height: 800)
        request.creator = "claude"
        let creation = try await library.beginCreation(request, file: nil)
        let (_, agents, _) = try await library.stageLinuxSetUp(creation) { _ in }
        #expect(agents.sound == .quiet)

        let (_, desktop, _) = try await stageDesktop()
        try await store.commitStaged(desktop.id)
        try await library.record(.microphone(true), for: desktop)
        let source = try await library.machine(named: "desk")
        let persons = try await library.clone(
            source, files: nil, snapshot: nil, as: "desk-copy", isEphemeral: false, owner: nil)
        let agentsClone = try await library.clone(
            source, files: nil, snapshot: nil, as: "desk-agent", isEphemeral: false, owner: nil, creator: "claude")

        #expect(persons.sound == .standard && agentsClone.sound == .quiet)
    }
}
