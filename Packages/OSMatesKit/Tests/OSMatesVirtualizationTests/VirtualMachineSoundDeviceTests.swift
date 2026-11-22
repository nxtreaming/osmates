import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing
import Virtualization

@testable import OSMatesVirtualization

// ADR-0144 points 1 and 2: every macOS machine has one virtio sound device with an input and an output stream, whose
// host objects alone follow the run's sound; a Linux machine has it only with sound settings (ADR-0144 point 10).
@Suite struct VirtualMachineSoundDeviceTests {
    static func mac(_ sound: FrameworkSound?) -> VirtualMachineSpec {
        var spec = VirtualMachineSpec(
            name: "mac", cpuCount: 4, memorySize: 8 << 30,
            boot: .macOS(
                MacOSBoot(hardwareModel: URL(filePath: "/vm/model"), auxiliaryStorage: URL(filePath: "/vm/aux"))),
            display: DisplaySpec(width: 1920, height: 1200), guestSystem: .macOS, sound: .standard)
        spec.frameworkSound = sound
        return spec
    }

    static var builder: VirtualMachineConfigurationBuilder {
        VirtualMachineConfigurationBuilder(macGuestTools: URL(filePath: "/Applications/OSMates.app"))
    }

    // The guest lists both streams from one device, with input first.
    static func streams(_ devices: [VZAudioDeviceConfiguration]) throws
        -> (input: VZVirtioSoundDeviceInputStreamConfiguration, output: VZVirtioSoundDeviceOutputStreamConfiguration)
    {
        #expect(devices.count == 1)
        let device = try #require(devices.first as? VZVirtioSoundDeviceConfiguration)
        #expect(device.streams.count == 2)
        let input = try #require(device.streams.first as? VZVirtioSoundDeviceInputStreamConfiguration)
        let output = try #require(device.streams.last as? VZVirtioSoundDeviceOutputStreamConfiguration)
        return (input, output)
    }

    @Test func aMacOSMachineHasOneSoundDeviceWithAnInputAndAnOutput() throws {
        let devices = Self.builder.audioDevices(for: Self.mac(FrameworkSound(plays: true, records: true, source: true)))

        let (input, output) = try Self.streams(devices)

        #expect(output.sink is VZHostAudioOutputStreamSink)
        #expect(input.source is VZHostAudioInputStreamSource)
    }

    @Test func aMutedRunHasNoSink() throws {
        let devices = Self.builder.audioDevices(
            for: Self.mac(FrameworkSound(plays: false, records: true, source: true)))

        let (input, output) = try Self.streams(devices)

        #expect(output.sink == nil)
        #expect(input.source is VZHostAudioInputStreamSource)
    }

    @Test func aRunThatDoesNotRecordHasNoSource() throws {
        let devices = Self.builder.audioDevices(
            for: Self.mac(FrameworkSound(plays: true, records: false, source: false)))

        let (input, output) = try Self.streams(devices)

        #expect(input.source == nil, "the guest records silence and the Mac's input stays closed")
        #expect(output.sink is VZHostAudioOutputStreamSink)
    }

    // The installer's, and any spec osmatesd did not launch.
    @Test func aSpecWithoutFrameworkSoundIsSilent() throws {
        let (input, output) = try Self.streams(Self.builder.audioDevices(for: Self.mac(nil)))

        #expect(input.source == nil && output.sink == nil)
    }

    // The set the engine built: a Mac without an input, or a restore of a run saved without a source (ADR-0144 point
    // 8), and a set no worker built.
    @Test func aRecordingRunWithoutABuiltSourceHasNone() throws {
        for sound in [
            FrameworkSound(plays: true, records: true, source: false), FrameworkSound(plays: true, records: true),
        ] {
            #expect(try Self.streams(Self.builder.audioDevices(for: Self.mac(sound))).input.source == nil)
        }
    }

    // Saved memory holds the hardware it ran with, so the settings never change it.
    @Test func theDeviceIsTheSameWhateverTheSettings() throws {
        let sounds: [FrameworkSound?] = [
            FrameworkSound(plays: true, records: true, source: true), FrameworkSound(plays: true, records: false),
            FrameworkSound(plays: false, records: true, source: false), .silent, nil,
        ]
        for sound in sounds {
            let (input, output) = try Self.streams(Self.builder.audioDevices(for: Self.mac(sound)))
            #expect(type(of: input) == VZVirtioSoundDeviceInputStreamConfiguration.self)
            #expect(type(of: output) == VZVirtioSoundDeviceOutputStreamConfiguration.self)
        }
    }

    static func linux(_ sound: SoundSettings?) -> VirtualMachineSpec {
        var spec = VirtualMachineSpec(
            name: "debian", cpuCount: 2, memorySize: 2 << 30,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/vm/vmlinuz"), commandLine: "console=hvc0")),
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1280, height: 800), guestSystem: .linux, sound: sound)
        spec.frameworkSound = FrameworkSound(plays: true, records: true, source: true)
        return spec
    }

    // The run's sound decides only the host objects, on Linux as on macOS.
    @Test func aLinuxDesktopsDevicesAreTheSameWhateverTheSettings() throws {
        for sound in [FrameworkSound(plays: false, records: true, source: false), .silent] {
            var spec = Self.linux(.standard)
            spec.frameworkSound = sound
            let (output, input) = try Self.linuxStreams(Self.builder.audioDevices(for: spec))
            #expect(output.sink == nil && input.source == nil)
        }
    }

    @Test func aLinuxMachineHasNoSoundDevice() throws {
        let configuration = try Self.builder.assemble(for: Self.linux(nil), networkAttachment: nil)

        #expect(configuration.audioDevices.isEmpty)
    }

    // Each stream is a device of its own, the output's first: Linux makes each device a card whose first PCM device
    // is its one stream, which is the one a sound server opens.
    static func linuxStreams(_ devices: [VZAudioDeviceConfiguration]) throws
        -> (output: VZVirtioSoundDeviceOutputStreamConfiguration, input: VZVirtioSoundDeviceInputStreamConfiguration)
    {
        #expect(devices.count == 2)
        let first = try #require(devices.first as? VZVirtioSoundDeviceConfiguration)
        let second = try #require(devices.last as? VZVirtioSoundDeviceConfiguration)
        #expect(first.streams.count == 1 && second.streams.count == 1)
        let output = try #require(first.streams.first as? VZVirtioSoundDeviceOutputStreamConfiguration)
        let input = try #require(second.streams.first as? VZVirtioSoundDeviceInputStreamConfiguration)
        return (output, input)
    }

    // A Linux desktop gets an output device, then an input device, and the other devices stay as they were: the
    // framework keeps the network device's slot ahead of them all.
    @Test func aLinuxDesktopHasAnOutputDeviceThenAnInputDeviceAndKeepsTheOthers() throws {
        let without = try Self.builder.assemble(for: Self.linux(nil), networkAttachment: VZNATNetworkDeviceAttachment())
        let with = try Self.builder.assemble(
            for: Self.linux(.standard), networkAttachment: VZNATNetworkDeviceAttachment())

        let (output, input) = try Self.linuxStreams(with.audioDevices)
        #expect(output.sink is VZHostAudioOutputStreamSink && input.source is VZHostAudioInputStreamSource)
        #expect(with.networkDevices.count == 1 && without.networkDevices.count == 1)
        #expect(with.storageDevices.count == without.storageDevices.count)
        #expect(with.directorySharingDevices.count == without.directorySharingDevices.count)
        #expect(with.socketDevices.count == 1 && with.graphicsDevices.count == without.graphicsDevices.count)
        #expect(with.entropyDevices.count == 1 && with.usbControllers.count == without.usbControllers.count)
    }
}

// What a Virtualization machine reports of its sound: the settings for the next start beside this run's streams.
@Suite struct FrameworkSoundStateTests {
    // The Mac's input is read for a run that can have a source, and a restore keeps the saved run's set (ADR-0144 point
    // 8): one saved without a source gets none on a Mac that gained an input since.
    @MainActor @Test func theEngineBuildsTheSourceOnceAndKeepsASavedRunsSet() {
        let reads = Locked(0)
        let host = VirtualizationEngine.FrameworkSoundHost(
            hasInput: {
                reads.withLock { $0 += 1 }
                return true
            }, microphoneAccess: { .granted })
        var spec = VirtualMachineSoundDeviceTests.mac(FrameworkSound(plays: true, records: true))
        #expect(VirtualizationEngine.soundState(for: spec, host: host)?.thisRun.source == true)
        #expect(VirtualizationEngine.soundState(for: spec, host: nil)?.thisRun.source == false)
        #expect(reads.value == 1)

        spec.savedState = .suspension
        spec.sound = SoundSettings(muted: false, microphone: true)
        spec.frameworkSound = FrameworkSound(plays: true, records: true, source: false)
        let restored = VirtualizationEngine.soundState(for: spec, host: host)
        #expect(restored?.thisRun == spec.frameworkSound && restored?.microphone == .unavailable)
        spec.frameworkSound = FrameworkSound(plays: true, records: false)
        #expect(VirtualizationEngine.soundState(for: spec, host: host)?.thisRun.source == false)
        #expect(reads.value == 1, "no read for a set that cannot have a source")
    }

    // A Mac without an input when the run was built, or a restore of a run saved without one.
    @Test func aRecordingRunWithoutASourceIsUnavailable() {
        let state = FrameworkSoundState(
            settings: SoundSettings(muted: false, microphone: true),
            thisRun: FrameworkSound(plays: true, records: true, source: false), access: .granted)
        #expect(state.microphone == .unavailable && state.status.thisRun?.source == false)
    }

    @Test func reportsTheRunAndTheSettings() {
        let run = FrameworkSound(plays: true, records: true, source: true)
        var state = FrameworkSoundState(
            settings: SoundSettings(muted: false, microphone: true), thisRun: run, access: .granted)
        #expect(state.microphone == .connected)
        #expect(state.status.thisRun == run)

        state.settings = .quiet
        #expect(state.microphone == .untilStop)
        #expect(state.report == SoundReport(settings: .quiet, thisRun: run, microphone: .untilStop, access: .granted))
    }

    @Test func aRunUnderALeaseIsHeldWhileTheAgentDrives() {
        var state = FrameworkSoundState(
            settings: SoundSettings(muted: false, microphone: true),
            thisRun: FrameworkSound(plays: true, records: false, source: false))
        state.agentDrives = true
        #expect(state.microphone == .heldForAgent)
        state.agentDrives = false
        #expect(state.microphone == .nextStart)
    }

    // macOS asks when the framework opens the Mac's input, so the answer is read until it comes.
    @Test func watchesMacOSsAnswerOnlyWhileTheRunRecordsAndNoneCame() {
        let recording = FrameworkSound(plays: false, records: true, source: true)
        let withoutSource = FrameworkSound(plays: false, records: true, source: false)
        #expect(FrameworkSoundState(settings: .standard, thisRun: recording, access: .undetermined).watchesAccess)
        #expect(!FrameworkSoundState(settings: .standard, thisRun: recording, access: .granted).watchesAccess)
        #expect(!FrameworkSoundState(settings: .standard, thisRun: withoutSource, access: .undetermined).watchesAccess)
        #expect(!FrameworkSoundState(settings: .standard, thisRun: .silent, access: .undetermined).watchesAccess)
    }
}
