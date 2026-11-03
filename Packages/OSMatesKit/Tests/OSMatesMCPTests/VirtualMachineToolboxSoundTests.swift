import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import Testing

// `vm info` names the Mac's sound devices; `vm_info` says the Mac's default output and input (ADR-0099). A macOS run
// on Virtualization.framework keeps its streams (ADR-0144).
@Suite struct VirtualMachineToolboxSoundTests {
    static let playing = SoundStatus(
        settings: SoundSettings(muted: false, microphone: true),
        output: SoundOutput(
            frames: 96_000, peak: -6.02, device: "MacBook Pro Speakers", underruns: 1,
            latency: SoundLatency(osmates: .milliseconds(12), device: .milliseconds(9))),
        input: SoundInput(frames: 48_000, device: "MacBook Pro Microphone"), microphone: .live, access: .granted)

    @Test func namesTheMacsDevicesForThePersonOnly() {
        let person = VirtualMachineToolbox.describe(Self.playing, namesMacDevices: true)
        #expect(
            person
                == "Sound: plays on MacBook Pro Speakers, the guest played 2.0 s, peak -6.0 dBFS, 1 underruns, latency 12 "
                + "ms of OSMates' and 9 ms of the device's; microphone live from MacBook Pro Microphone, 1.0 s recorded; "
                + "macOS allows OSMates the microphone.")
        let agent = VirtualMachineToolbox.describe(Self.playing, namesMacDevices: false)
        #expect(!agent.contains("MacBook Pro"))
        #expect(agent.contains("plays on the Mac's default output") && agent.contains("from the Mac's default input"))
    }

    @Test func describesAStoppedEngineMachine() {
        let stopped = VirtualMachineToolbox.describe(SoundStatus(settings: .quiet), namesMacDevices: true)
        #expect(stopped == "Sound: muted; microphone off.")
    }

    // vm info, vm set and vm_info say what this run keeps where the settings changed since it started (ADR-0144).
    @Test func describesARunThatKeepsItsSound() {
        let run = FrameworkSound(plays: true, records: true)
        let muted = SoundStatus(settings: .quiet, thisRun: run, microphone: .untilStop, access: .granted)
        #expect(
            VirtualMachineToolbox.describe(muted, namesMacDevices: true)
                == "Sound: muted from the next start from its disk; this run plays until it stops; microphone off "
                + "from the next start from its disk; this run still hears the Mac's microphone; macOS allows OSMates "
                + "the microphone.")
        let unmuted = SoundStatus(
            settings: SoundSettings(muted: false, microphone: true),
            thisRun: FrameworkSound(plays: false, records: false),
            microphone: .nextStart, access: .undetermined)
        #expect(
            VirtualMachineToolbox.describe(unmuted, namesMacDevices: true)
                == "Sound: on from the next start from its disk; this run plays nothing; microphone on from the next "
                + "start from its disk that no agent's session holds; macOS has not asked for the microphone.")
        let same = SoundStatus(
            settings: SoundSettings(muted: false, microphone: true), thisRun: run, microphone: .connected,
            access: .granted)
        #expect(
            VirtualMachineToolbox.describe(same, namesMacDevices: false)
                == "Sound: plays on the Mac's default output; microphone on for this run: the guest hears the Mac's "
                + "microphone when it records; macOS allows OSMates the microphone.")
    }

    // The framework names no device, so an agent and the person read the same line.
    @Test func anAgentLearnsNoMacDeviceOnVirtualization() {
        let status = SoundStatus(
            settings: .standard, thisRun: FrameworkSound(plays: true, records: false), microphone: .off)
        #expect(status.withoutMacDevices == status)
        #expect(
            VirtualMachineToolbox.describe(status, namesMacDevices: true)
                == VirtualMachineToolbox.describe(status, namesMacDevices: false))
    }

    @Test func vmInfoHasASoundLineForMachinesWithSound() {
        let windows = MachineConfiguration(
            name: "win", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: nil, account: GuestAccount(user: "dat"))
        let info = MachineInfo(
            status: VirtualMachineStatus(id: windows.id, name: "win", state: .running), configuration: windows,
            sound: Self.playing)
        #expect(VirtualMachineToolbox.describe(info).description.contains("Sound: plays on the Mac's default output"))
        #expect(
            VirtualMachineToolbox.describe(info, namesMacDevices: true).description.contains("MacBook Pro Speakers"))
        var linux = info
        linux.sound = nil
        #expect(!VirtualMachineToolbox.describe(linux).description.contains("Sound:"))
    }
}

extension VirtualMachineToolboxTests {
    // vm_info, in its text and its structured content, and the info resource name none of the Mac's sound devices,
    // which the worker reports (ADR-0099 point 13).
    @Test func agentsLearnNoMacSoundDevice() async throws {
        var spec = VirtualMachineSpec(
            name: "win", cpuCount: 2, memorySize: 4 << 30,
            boot: .firmware(
                FirmwareBoot(
                    code: URL(filePath: "/firmware/code.fd"), variables: URL(filePath: "/machine/nvram.bin"),
                    processor: .standard)),
            display: DisplaySpec(width: 1024, height: 768))
        spec.id = VirtualMachineID()
        spec.guestSystem = .windows
        spec.sound = .standard
        _ = try await harness.supervisor.start(spec)
        _ = try await harness.supervisor.checkIn(spec.id, worker: 7, control: control)
        try await harness.supervisor.report(.running, detail: nil, for: spec.id)
        control.soundDevices = ("MacBook Pro Speakers", "MacBook Pro Microphone")
        #expect(try await harness.supervisor.info(of: "win").sound?.output?.device == "MacBook Pro Speakers")

        let info = try await harness.callTool("vm_info", ["vm": "win"])
        let resource = try #require(
            try await harness.modern(1, "resources/read", ["uri": "osmates://win/info"])["result"])

        #expect(info["structuredContent"]?["sound"]?["output"]?["frames"] != nil)
        #expect(resource["contents"]?.arrayValue?.first?["text"]?.stringValue?.contains("\"frames\"") == true)
        for answer in [info, resource] {
            let json = String(decoding: try JSONEncoder().encode(answer), as: UTF8.self)
            #expect(!json.contains("MacBook Pro"), "\(json)")
        }
    }
}
