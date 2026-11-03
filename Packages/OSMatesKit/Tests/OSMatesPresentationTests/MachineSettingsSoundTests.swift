import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// The Sound pane is an engine machine's, and its toggles change through osmatesd (ADR-0099).
extension MachineSettingsModelTests {
    @Test func showsTheSoundPaneOnlyForEngineMachines() async throws {
        let linux = try await model(try await machine(), pane: .sound)
        #expect(!linux.hasSound && linux.sound == nil)
        #expect(linux.pane == .hardware, "a link to the Sound pane opens Hardware")
        let windows = try await model(try await windows("win"))
        #expect(windows.hasSound)
        #expect(windows.sound?.settings == .quiet, "made before sound: muted")
    }

    @Test func changesMuteAndMicrophone() async throws {
        let model = try await model(try await windows("win", display: DisplaySpec(width: 2560, height: 1600, scale: 2)))
        await model.setMuted(false)
        await model.setMicrophone(true)
        #expect(model.sound?.settings == SoundSettings(muted: false, microphone: true))
        #expect(model.error(of: .mute) == nil && model.error(of: .microphone) == nil)
        #expect(try await store.machines().first { $0.name == "win" }?.sound?.microphone == true)
    }
}

extension MachineWindowModelTests {
    @Test func hasSoundOnTheEngineOnly() {
        #expect(MachineTraits(engine: .hypervisor, system: .windows).hasSound)
        #expect(!MachineTraits(engine: .virtualization, system: .linux).hasSound)
    }

    // The window's Mute and Microphone go through osmatesd, which refuses them on Virtualization.framework.
    @Test func sendsMuteAndMicrophoneThroughOsmatesd() async throws {
        let (model, machine, run) = try await running()
        let refusal = ServiceError.soundNotOnThisMachine(SoundError.notOnThisMachine.description)
        await #expect(throws: refusal) { try await model.setMuted(false) }
        await #expect(throws: refusal) { try await model.setMicrophone(true) }
        #expect(control.appliedChanges.isEmpty)
        try await stop(model, machine, run)
    }
}
