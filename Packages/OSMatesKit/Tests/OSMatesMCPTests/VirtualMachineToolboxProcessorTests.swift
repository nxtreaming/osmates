import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import Testing

// What vm_info and vm info say of an engine machine's processor, after the disk lines (ADR-0096, ADR-0075).
@Suite struct VirtualMachineToolboxProcessorTests {
    static func info(_ machine: MachineConfiguration) -> MachineInfo {
        MachineInfo(
            status: VirtualMachineStatus(id: machine.id, name: machine.name, state: .stopped),
            configuration: machine, disk: DiskUsage(size: 64 << 30, allocated: 13_314_398_618))
    }

    @Test func describesTheProcessor() throws {
        var machine = MachineConfiguration(
            name: "windev", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: nil, account: GuestAccount(user: "dat"))
        machine.origin = MachineOrigin(machine: VirtualMachineID(), name: "winbase")

        let lines = VirtualMachineToolbox.describe(Self.info(machine)).description.split(separator: "\n").map(
            String.init)

        let processor = try #require(lines.firstIndex { $0.hasPrefix("Processor:") })
        #expect(lines[processor] == "Processor: OSMates Virtual CPU by OSMates, 3072 MHz, ID 610F0000.")
        #expect(lines[processor - 1] == "Its disk takes 12.4 of 64 GiB on the Mac.")
        #expect(lines[processor + 1] == "Cloned from winbase.")
        #expect(
            VirtualMachineToolbox.describe(
                ProcessorModel(manufacturer: "OSMates Test", name: "Lab CPU", clockSpeed: 2468, midr: 0x610F_0001)
            ).description
                == "Processor: Lab CPU by OSMates Test, 2468 MHz, ID 610F0001.")
    }

    @Test func aMachineOnVirtualizationHasNone() {
        let machine = MachineConfiguration(
            name: "dev", cpuCount: 2, memorySize: 2 << 30, diskSize: 16 << 30, network: nil,
            account: GuestAccount(user: "dat"))

        #expect(!VirtualMachineToolbox.describe(Self.info(machine)).description.contains("Processor:"))
    }
}
