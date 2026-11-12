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

    // A Linux machine on Virtualization.framework without settings has no device and refuses both (ADR-0144 point 10).
    @Test func aLinuxMachineWithoutSettingsRefusesSound() {
        let spec = Self.spec(of: Self.machine(.linux))
        #expect(spec.sound == nil && !spec.takesSound)
        #expect(throws: SoundError.notOnThisMachine) { try MachineSettingChange.mute(true).validate(for: spec) }
        #expect(throws: SoundError.notOnThisMachine) { try MachineSettingChange.microphone(true).validate(for: spec) }
        #expect(
            SoundError.notOnThisMachine.description
                == "This Linux machine has no sound device: only machines on OSMates' own engine, and Debian 13 "
                + "Desktop and Omarchy machines and their clones, have one.")
    }

    // A Linux desktop's settings give it the device, and both apply from its next start as on macOS.
    @Test func aLinuxDesktopTakesSoundWithItsSettings() throws {
        let machine = Self.machine(.linux, sound: .standard)
        try machine.validate()
        #expect(machine.takesSound)
        var spec = Self.spec(of: machine)
        #expect(spec.sound == .standard && spec.takesSound)
        try spec.validate()
        for change in [MachineSettingChange.mute(true), .microphone(true)] {
            #expect(change.timing == .live)
            try change.validate(for: spec)
            change.apply(to: &spec)
        }
        #expect(spec.sound == SoundSettings(muted: true, microphone: true))
    }

    // A macOS machine on Virtualization.framework takes both, which apply from its next start (ADR-0144).
    @Test func takesSoundOnMacOS() throws {
        var machine = Self.machine(.macOS, sound: SoundSettings(muted: false, microphone: true))
        machine.display = DisplaySpec(width: 1920, height: 1200)
        try machine.validate()
        var spec = Self.spec(of: machine)
        #expect(spec.sound == machine.sound && spec.takesSound)
        try spec.validate()
        for change in [MachineSettingChange.mute(true), .microphone(false)] {
            #expect(change.timing == .live)
            try change.validate(for: spec)
            change.apply(to: &spec)
        }
        #expect(spec.sound == .quiet)
    }

    // One rule for config.json, the spec and the machine's window: Linux on Virtualization.framework goes without unless
    // its creation gave it settings (ADR-0144 point 10).
    @Test func onlyLinuxOnVirtualizationGoesWithoutSound() {
        for system in GuestOperatingSystem.allCases {
            #expect(VirtualMachineEngineKind.hypervisor.takesSound(system))
            #expect(VirtualMachineEngineKind.virtualization.takesSound(system) == (system == .macOS))
            for sound in [nil, SoundSettings.quiet] {
                let machine = Self.machine(system, sound: sound)
                #expect(
                    machine.takesSound == (system != .linux || sound != nil), "\(system) \(String(describing: sound))")
                #expect(Self.spec(of: machine).takesSound == machine.takesSound)
            }
        }
        #expect(!VirtualMachineEngineKind.virtualization.takesSound(nil))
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

// What a run on Virtualization.framework plays and records, fixed at its launch (ADR-0144).
@Suite struct FrameworkSoundTests {
    @Test func aRunPlaysUnlessMuted() {
        #expect(FrameworkSound(.standard, leased: false).plays)
        #expect(!FrameworkSound(.quiet, leased: false).plays)
        #expect(FrameworkSound(.standard, leased: true).plays, "a lease leaves the output alone")
    }

    @Test func aRunRecordsOnlyWithTheMicrophoneOnAndNoLease() {
        let on = SoundSettings(muted: false, microphone: true)
        #expect(FrameworkSound(on, leased: false).records)
        #expect(!FrameworkSound(.standard, leased: false).records)
        #expect(!FrameworkSound(on, leased: true).records)
    }

    // A paused lease stays in the book, which the launch asks: its agent may resume at any time.
    @Test func aPausedLeaseAlsoLeavesTheInputOut() throws {
        let machine = VirtualMachineID()
        let holder = LeaseHolder(
            session: .process(MachineOwner(processIdentifier: 7, startedAt: .now)), clientKey: "claude",
            name: "claude-code", displayName: "claude-code")
        var book = LeaseBook()
        _ = try book.acquire(machine, by: holder, minutes: nil, at: .now)
        #expect(book.pause(machine, at: .now)?.isPaused == true)
        let on = SoundSettings(muted: true, microphone: true)
        #expect(FrameworkSound(on, leased: book.lease(of: machine) != nil) == .silent)
    }

    @Test func silentHasNeither() {
        #expect(FrameworkSound.silent == FrameworkSound(plays: false, records: false))
    }

    // Each row: the setting, whether the run records, whether an agent drives, and the state.
    @Test(arguments: [
        (false, false, false, MicrophoneState.off), (false, false, true, .off),
        (false, true, false, .untilStop), (false, true, true, .untilStop),
        (true, true, false, .connected), (true, true, true, .connected),
        (true, false, false, .nextStart), (true, false, true, .heldForAgent),
    ])
    func theMicrophoneStates(setting: Bool, records: Bool, agentDrives: Bool, state: MicrophoneState) {
        let run = FrameworkSound(plays: true, records: records, source: records)
        #expect(run.microphone(setting: setting, agentDrives: agentDrives, access: .granted) == state)
        #expect(run.microphone(setting: setting, agentDrives: agentDrives, access: nil) == state)
    }

    // A run not built yet, as osmatesd has it until the worker reports, counts as having its source.
    @Test func aRecordingRunIsDeniedOrUnavailable() {
        let run = FrameworkSound(plays: false, records: true, source: true)
        let withoutSource = FrameworkSound(plays: false, records: true, source: false)
        #expect(run.microphone(setting: true, agentDrives: false, access: .denied) == .denied)
        #expect(withoutSource.microphone(setting: true, agentDrives: false, access: .undetermined) == .unavailable)
        #expect(run.microphone(setting: true, agentDrives: false, access: .undetermined) == .connected)
        #expect(
            FrameworkSound(plays: false, records: true).microphone(setting: true, agentDrives: false, access: nil)
                == .connected)
        #expect(withoutSource.microphone(setting: false, agentDrives: false, access: .denied) == .untilStop)
    }

    // ADR-0144 point 8: a source needs a run that records and the Mac's default input, and a restore never builds one
    // its saved run lacked, so it does not read the Mac's input for it.
    @Test func aBuildHasASourceOnlyWhereTheRunRecordsAndTheMacHasAnInput() {
        var reads = 0
        func input(_ has: Bool) -> () -> Bool {
            {
                reads += 1
                return has
            }
        }
        let decided = FrameworkSound(plays: true, records: true)
        #expect(decided.built(macHasInput: input(true)) == FrameworkSound(plays: true, records: true, source: true))
        #expect(decided.built(macHasInput: input(false)).source == false)
        #expect(reads == 2)

        #expect(FrameworkSound(plays: true, records: false).built(macHasInput: input(true)).source == false)
        let savedWithout = FrameworkSound(plays: true, records: true, source: false)
        #expect(savedWithout.built(macHasInput: input(true)) == savedWithout, "the Mac gained an input since")
        #expect(reads == 2, "neither reads the Mac's input")

        let savedWith = FrameworkSound(plays: false, records: true, source: true)
        #expect(savedWith.built(macHasInput: input(true)) == savedWith)
        #expect(savedWith.built(macHasInput: input(false)).source == false, "the Mac lost its input since")
    }

    @Test func aRunFollowsTheSettingsWhateverItsSource() {
        let on = SoundSettings(muted: false, microphone: true)
        #expect(FrameworkSound(plays: true, records: true, source: false).follows(on))
        #expect(FrameworkSound(on, leased: false).follows(on))
        #expect(!FrameworkSound(on, leased: true).follows(on))
        #expect(!FrameworkSound(plays: false, records: true).follows(on))
    }

    @Test func onlyLiveConnectedAndUntilStopReachTheGuest() {
        let reaching = MicrophoneState.allCases.filter(\.reachesGuest)
        #expect(reaching == [.live, .connected, .untilStop])
        #expect(
            MicrophoneState.nextStart.spoken == "on from the next start from its disk that no agent's session holds")
        #expect(
            MicrophoneState.untilStop.spoken
                == "off from the next start from its disk; this run still hears the Mac's microphone")
    }

    // A rejoin and a suspension carry it as osmatesd chose it and the worker built it.
    @Test func roundTripsInASpecAndASuspension() throws {
        let sound = FrameworkSound(plays: true, records: true, source: false)
        let suspension = Suspension(
            savedAt: .now, hostBuild: nil, bytes: 1, flushed: true, frameworkSound: sound, networkPath: .direct)
        #expect(try Suspension.decode(suspension.encoded()).frameworkSound == sound)
        var spec = Self.macOS
        spec.frameworkSound = sound
        #expect(try JSONDecoder().decode(VirtualMachineSpec.self, from: JSONEncoder().encode(spec)) == spec)
    }

    static let macOS = VirtualMachineSpec(
        name: "mac", cpuCount: 4, memorySize: 8 << 30,
        boot: .macOS(MacOSBoot(hardwareModel: URL(filePath: "/hw"), auxiliaryStorage: URL(filePath: "/aux"))),
        disks: [DiskSpec(image: URL(filePath: "/disk.img"))], display: DisplaySpec(width: 1920, height: 1200))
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
