import Foundation
import OSMatesDomain
import Testing

@Suite struct SoundSettingsTests {
    static func machine(_ system: GuestOperatingSystem, sound: SoundSettings? = nil) -> MachineConfiguration {
        MachineConfiguration(
            name: "vm", operatingSystem: system, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30, network: nil,
            account: GuestAccount(user: "dat"), sound: sound)
    }

    static func spec(of machine: MachineConfiguration) -> VirtualMachineSpec {
        machine.spec(in: MachineBundle(library: URL(filePath: "/Machines"), id: machine.id))
    }

    @Test func standardPlaysAndQuietMutes() {
        #expect(SoundSettings.standard == SoundSettings(muted: false, microphone: false))
        #expect(SoundSettings.quiet == SoundSettings(muted: true, microphone: false))
    }

    // Mute and the microphone change live on an engine machine, from quiet when it has no settings yet.
    @Test func appliesMuteAndMicrophoneToConfigurationAndSpec() throws {
        var machine = Self.machine(.windows)
        var spec = Self.spec(of: machine)
        #expect(spec.sound == .quiet)
        for change in [MachineSettingChange.mute(false), .microphone(true)] {
            #expect(change.timing == .live)
            try change.validate(for: spec)
            change.apply(to: &machine)
            change.apply(to: &spec)
        }
        #expect(machine.sound == SoundSettings(muted: false, microphone: true))
        #expect(spec.sound == machine.sound)
        #expect(MachineSettingChange.mute(true).description == "mute on")
        #expect(MachineSettingChange.microphone(false).description == "microphone off")
    }

    @Test(arguments: [GuestOperatingSystem.linux, .macOS])
    func refusesSoundOnVirtualization(system: GuestOperatingSystem) {
        let spec = Self.spec(of: Self.machine(system))
        #expect(spec.sound == nil)
        #expect(throws: SoundError.notOnThisEngine) { try MachineSettingChange.mute(true).validate(for: spec) }
        #expect(throws: SoundError.notOnThisEngine) { try MachineSettingChange.microphone(true).validate(for: spec) }
        // A macOS machine's spec fails sooner, without a display.
        guard system == .linux else { return }
        var withSound = spec
        withSound.sound = .standard
        #expect(throws: VirtualMachineSpecError.invalidSound(.notOnThisEngine)) { try withSound.validate() }
        #expect(throws: VirtualMachineSpecError.invalidSound(.notOnThisEngine)) {
            try Self.machine(system, sound: .quiet).validate()
        }
    }

    // config.json keeps the settings, and an engine machine without them is quiet.
    @Test func roundTripsInConfigJSON() throws {
        let machine = Self.machine(.windows, sound: SoundSettings(muted: false, microphone: true))
        let decoded = try MachineConfiguration.decode(try machine.encoded())
        #expect(decoded.sound == machine.sound)
        let without = try MachineConfiguration.decode(try Self.machine(.windows).encoded())
        #expect(without.sound == nil)
        #expect(Self.spec(of: without).sound == .quiet)
    }

    @Test func agentsSandboxMutes() {
        let request = MachinePreset.agentSandbox.apply(to: CloneRequest(source: "a", name: "b"))
        #expect(request.muted == true)
    }

    @Test func agentsReadNoMacDeviceName() {
        let status = SoundStatus(
            settings: .standard, output: SoundOutput(frames: 1, device: "Speakers"),
            input: SoundInput(frames: 1, device: "Microphone"), microphone: .live, access: .granted)
        #expect(status.withoutMacDevices.output?.device == nil && status.withoutMacDevices.input?.device == nil)
        #expect(status.withoutMacDevices.output?.frames == 1)
    }
}

@Suite struct MicrophonePolicyTests {
    @Test func offAsksNothingAndCapturesNothing() {
        var policy = MicrophonePolicy(setting: false, access: .undetermined)
        let asks1 = policy.guestCaptures(at: .seconds(1))
        #expect(!asks1)
        #expect(!policy.captures(at: .seconds(1)))
        #expect(policy.state(at: .seconds(1)) == .off)
    }

    // Turned on while the machine runs, macOS is asked at once, and once; zeros until the answer.
    @Test func asksOnceWhenTurnedOn() {
        var policy = MicrophonePolicy(setting: false, access: .undetermined)
        let asks2 = policy.set(true)
        #expect(asks2)
        #expect(policy.state(at: .seconds(1)) == .asking)
        let asks3 = policy.guestCaptures(at: .seconds(1))
        #expect(!asks3)
        #expect(!policy.captures(at: .seconds(1)))
        let asks4 = policy.set(true)
        #expect(!asks4)
        policy.answered(.granted)
        #expect(policy.captures(at: .seconds(1)))
        #expect(policy.state(at: .seconds(1)) == .live)
    }

    // A machine started with it on asks when the guest first records, and an alternate set alone asks nothing.
    @Test func asksAtTheFirstCaptureOfAMachineStartedWithItOn() {
        var policy = MicrophonePolicy(setting: true, access: .undetermined)
        #expect(policy.state(at: .zero) == .idle)
        let asks5 = policy.guestCaptures(at: .seconds(1))
        #expect(asks5)
        let asks6 = policy.guestCaptures(at: .seconds(1))
        #expect(!asks6)
        policy.answered(.denied)
        #expect(policy.state(at: .seconds(1)) == .denied)
        #expect(!policy.captures(at: .seconds(1)))
        let asks7 = policy.guestCaptures(at: .seconds(2))
        #expect(!asks7)
    }

    // Capture stays live 2 s after the guest's last transfer, then idle; turning it off stops at once.
    @Test func capturesWhileTheGuestRecordsAndAfterForTwoSeconds() {
        var policy = MicrophonePolicy(setting: true, access: .granted)
        let asks8 = policy.guestCaptures(at: .seconds(10))
        #expect(!asks8)
        #expect(policy.state(at: .milliseconds(11_900)) == .live)
        #expect(policy.state(at: .seconds(12)) == .idle)
        _ = policy.guestCaptures(at: .seconds(20))
        _ = policy.set(false)
        #expect(policy.state(at: .seconds(20)) == .off)
        #expect(!policy.captures(at: .seconds(20)))
    }

    // An agent's lease keeps the microphone from the guest and macOS from asking; the person's control lifts it.
    @Test func holdsTheMicrophoneWhileAnAgentDrives() {
        var policy = MicrophonePolicy(setting: true, access: .undetermined, agentDrives: true)
        let asks9 = policy.guestCaptures(at: .seconds(1))
        #expect(!asks9)
        #expect(policy.state(at: .seconds(1)) == .heldForAgent)
        let asks10 = policy.setAgentDrives(false, at: .seconds(1))
        #expect(asks10)
        policy.answered(.granted)
        #expect(policy.state(at: .seconds(1)) == .live)
        let asks11 = policy.setAgentDrives(true, at: .seconds(1))
        #expect(!asks11)
        #expect(!policy.captures(at: .seconds(1)))
    }

    @Test func aMacWithoutInputIsUnavailable() {
        var policy = MicrophonePolicy(setting: true, access: .granted)
        policy.setHasInput(false)
        _ = policy.guestCaptures(at: .seconds(5))
        #expect(policy.state(at: .seconds(5)) == .unavailable)
        #expect(!policy.captures(at: .seconds(5)))
        #expect(!policy.retriesInput(at: .seconds(10)), "nothing to try without a host")
    }

    // A failed start of the Mac's input is tried again a second later while the guest captures, and at once after the
    // person turns the microphone off and on.
    @Test func triesTheInputAgainAfterAFailedStart() {
        var policy = MicrophonePolicy(setting: true, access: .granted)
        _ = policy.guestCaptures(at: .seconds(1))
        policy.inputFailed(at: .seconds(1))
        #expect(policy.state(at: .seconds(1)) == .unavailable)
        #expect(!policy.retriesInput(at: .milliseconds(1900)))
        _ = policy.guestCaptures(at: .seconds(2))
        #expect(policy.retriesInput(at: .seconds(2)))
        #expect(!policy.retriesInput(at: .seconds(5)), "not once the guest stopped capturing")
        policy.inputStarted()
        _ = policy.guestCaptures(at: .seconds(6))
        #expect(policy.state(at: .seconds(6)) == .live)

        policy.inputFailed(at: .seconds(7))
        _ = policy.set(false)
        _ = policy.set(true)
        _ = policy.guestCaptures(at: .seconds(7))
        #expect(policy.state(at: .seconds(7)) == .live)
        #expect(!policy.retriesInput(at: .seconds(7)))
    }
}
