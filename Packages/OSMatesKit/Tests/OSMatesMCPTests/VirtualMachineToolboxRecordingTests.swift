import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import Testing

// `vm info` and `vm_info` say what the machine records of agents' sessions (ADR-0101 points 1 and 13).
@Suite struct VirtualMachineToolboxRecordingTests {
    @Test func vmInfoSaysWhatTheMachineRecords() {
        var machine = MachineConfiguration(
            name: "deb", operatingSystem: .linux, cpuCount: 2, memorySize: 4 << 30, diskSize: 16 << 30, network: nil,
            account: GuestAccount(user: "dat"))
        machine.recording = .video
        let info = MachineInfo(
            status: VirtualMachineStatus(id: machine.id, name: "deb", state: .stopped), configuration: machine)
        #expect(
            VirtualMachineToolbox.describe(info).description.contains(
                "Recording: screens, output and video, kept 14 days; agents can't read recordings through OSMates."))
        #expect(VirtualMachineToolbox.describe(RecordingSetting.off) == "Recording: off.")
        #expect(VirtualMachineToolbox.describe(RecordingSetting.on).hasPrefix("Recording: screens and output, "))
    }
}
