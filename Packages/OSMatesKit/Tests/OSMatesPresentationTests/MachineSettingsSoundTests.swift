import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// The Sound pane is an engine machine's and a macOS machine's, and its toggles change through osmatesd (ADR-0099,
// ADR-0144).
extension MachineSettingsModelTests {
    @Test func showsTheSoundPaneForEngineMachinesAndNotForLinux() async throws {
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

// A macOS machine on Virtualization.framework has the pane too, whose changes apply from the next start (ADR-0144).
extension MachineSettingsModelTests {
    func mac(_ name: String = "mac", sound: SoundSettings? = nil) async throws -> MachineConfiguration {
        var machine = try await machine(name)
        machine.operatingSystem = .macOS
        machine.clipboard = .off
        machine.memorySize = 4 << 30
        machine.display = DisplaySpec(width: 1920, height: 1200, scale: 2)
        machine.sound = sound
        try await store.update(machine)
        return machine
    }

    @Test func aMacOSMachineOnVirtualizationHasTheSoundPane() async throws {
        let model = try await model(try await mac(), pane: .sound)

        #expect(model.hasSound && model.pane == .sound)
        #expect(model.sound?.settings == .quiet && model.soundAppliesAtNextStart)
        await model.setMuted(false)
        #expect(model.error(of: .mute) == nil)
        #expect(try await store.machines().first { $0.name == "mac" }?.sound?.muted == false)
    }

    // The run keeps what it started with; the pane says so while the settings now differ, whether or not the Mac had
    // an input for its source.
    @Test func thePaneSaysThisRunKeepsItsSound() async throws {
        let mac = try await mac(sound: SoundSettings(muted: false, microphone: true))
        let run = FrameworkSound(plays: true, records: true, source: false)
        control.reportedSoundStatus = SoundStatus(
            settings: SoundSettings(muted: false, microphone: true), thisRun: run, microphone: .connected)
        _ = try await supervisor.startMachine(named: mac.name)
        _ = try await supervisor.checkIn(mac.id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: mac.id)
        let model = try await model(mac, pane: .sound)
        let started = try #require(model.sound)
        #expect(started.thisRun == run && started.settings == SoundSettings(muted: false, microphone: true))
        #expect(run.follows(started.settings), "the settings give what the run has")

        control.reportedSoundStatus = SoundStatus(settings: .quiet, thisRun: run, microphone: .untilStop)
        await model.setMicrophone(false)
        try await eventually(timeout: .seconds(3)) { model.sound?.microphone == .untilStop }

        let changed = try #require(model.sound)
        #expect(changed.thisRun == run && changed.settings == .quiet)
        #expect(!run.follows(changed.settings))
    }

    @Test func aLinuxMachineOnVirtualizationHasNone() async throws {
        let model = try await model(try await machine(), pane: .sound)

        #expect(!model.hasSound && model.sound == nil && !model.soundAppliesAtNextStart)
    }

    // A Linux desktop has the pane from its creation's settings, as a macOS machine does (ADR-0144 point 10).
    @Test func aLinuxDesktopHasTheSoundPane() async throws {
        var desktop = try await machine("desk")
        desktop.sound = .standard
        try await store.update(desktop)
        let model = try await model(desktop, pane: .sound)

        #expect(model.hasSound && model.pane == .sound && model.soundAppliesAtNextStart)
        await model.setMicrophone(true)
        #expect(model.error(of: .microphone) == nil)
        #expect(try await store.machines().first { $0.name == "desk" }?.sound?.microphone == true)
    }
}

extension MachineWindowModelTests {
    @Test func hasSoundOnTheEngineOnly() {
        #expect(MachineTraits(engine: .hypervisor, system: .windows).hasSound)
        #expect(!MachineTraits(engine: .virtualization, system: .linux).hasSound)
    }

    // A Linux machine on Virtualization.framework has the Sound item when its spec has the device (ADR-0144 point 10).
    @Test func aLinuxDesktopHasSoundFromItsSpec() {
        func traits(_ sound: SoundSettings?) -> MachineTraits {
            let spec = VirtualMachineSpec(
                name: "desk", cpuCount: 2, memorySize: 2 << 30,
                boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/vm/nvram.bin"))), guestSystem: .linux, sound: sound)
            let runner = VirtualMachineRunner(
                id: spec.id, worker: 7, coordinator: FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec)),
                engine: engine, hostNetwork: FakeHostNetwork(), guestAgents: .success(FakeGuestAgent.packages))
            return MachineWindowModel(spec: spec, runner: runner, service: supervisor, worker: 7).traits
        }

        #expect(!traits(nil).hasSound)
        #expect(traits(.standard).hasSound && traits(.standard).changesSound)
        #expect(
            !MachineTraits(engine: .virtualization, system: .linux, origin: .installation, takesSound: true).hasSound)
    }

    // A creation's install and set-up boots are silent and have no settings yet.
    @Test func aMacOSMachineOnVirtualizationHasSound() {
        #expect(MachineTraits(engine: .virtualization, system: .macOS, origin: .library(isEphemeral: false)).hasSound)
        #expect(MachineTraits(engine: .virtualization, system: .macOS, origin: .specFile).hasSound)
        #expect(!MachineTraits(engine: .virtualization, system: .macOS, origin: .installation).hasSound)
        #expect(MachineTraits(engine: .hypervisor, system: .windows, origin: .installation).hasSound)
    }

    // A spec file's machine on Virtualization.framework shows its sound, and osmatesd takes no change of it, so Mute
    // and Microphone are off in its toolbar item and in Machine > Sound (ADR-0144 point 4).
    @Test func aSpecFilesMacOSMachineOnlyShowsItsSound() {
        #expect(!MachineTraits(engine: .virtualization, system: .macOS, origin: .specFile).changesSound)
        #expect(
            MachineTraits(engine: .virtualization, system: .macOS, origin: .library(isEphemeral: true)).changesSound)
        #expect(MachineTraits(engine: .virtualization, system: .macOS).changesSound, "until osmatesd says")
        #expect(MachineTraits(engine: .hypervisor, system: .windows, origin: .specFile).changesSound)
        #expect(
            !MachineTraits(engine: .virtualization, system: .linux, origin: .library(isEphemeral: false)).changesSound)
    }

    // The window's Mute and Microphone go through osmatesd, which refuses them for Linux on Virtualization.framework.
    @Test func sendsMuteAndMicrophoneThroughOsmatesd() async throws {
        let (model, machine, run) = try await running()
        let refusal = ServiceError.soundNotOnThisMachine(SoundError.notOnThisMachine.description)
        await #expect(throws: refusal) { try await model.setMuted(false) }
        await #expect(throws: refusal) { try await model.setMicrophone(true) }
        #expect(control.appliedChanges.isEmpty)
        try await stop(model, machine, run)
    }
}
