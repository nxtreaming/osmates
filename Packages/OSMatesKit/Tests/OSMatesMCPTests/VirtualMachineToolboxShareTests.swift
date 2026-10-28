import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import Testing

// What vm_info and vm info say of a machine's shares; no tool changes them (ADR-0043).
@Suite struct VirtualMachineToolboxShareTests {
    static let work = SharedFolder(name: "work", folder: URL(filePath: "/Users/dat/work"))
    static let docs = SharedFolder(name: "docs", folder: URL(filePath: "/Users/dat/docs"), readOnly: true)

    static func machine(shares: [SharedFolder]) -> MachineConfiguration {
        MachineConfiguration(
            name: "win", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: nil, account: GuestAccount(user: "dat"), shares: shares)
    }

    @Test func describesTheSharesOfAStoppedMachine() {
        let machine = Self.machine(shares: [Self.work, Self.docs])
        let info = MachineInfo(
            status: VirtualMachineStatus(id: machine.id, name: "win", state: .stopped), configuration: machine)
        #expect(
            VirtualMachineToolbox.describeShares(info).description
                == "Shares: work (/Users/dat/work), docs (/Users/dat/docs, read-only).")
        #expect(VirtualMachineToolbox.describe(info).description.contains("Shares: work"))
        let none = MachineInfo(
            status: VirtualMachineStatus(id: machine.id, name: "win", state: .stopped),
            configuration: Self.machine(shares: []))
        #expect(VirtualMachineToolbox.describe(none).description.contains("No shares."))
    }

    @Test func namesTheGuestsDriveAndWhatItDoesNotSee() {
        let machine = Self.machine(shares: [Self.work, Self.docs])
        let info = MachineInfo(
            status: VirtualMachineStatus(id: machine.id, name: "win", state: .running), configuration: machine,
            agent: GuestAgentStatus(
                guest: GuestInfo(
                    hostname: "win", operatingSystem: "Windows 11 Pro 24H2", kernel: "10.0.26100.1", addresses: [],
                    sharesRoot: "Z:\\")),
            shares: [
                ShareStatus(share: Self.work),
                ShareStatus(
                    share: Self.docs, problem: "the worker cannot open /Users/dat/docs: Operation not permitted."),
            ])
        #expect(
            VirtualMachineToolbox.describeShares(info).description
                == "Shares, under Z:\\ in the guest: work (/Users/dat/work); the guest does not see docs (the worker "
                + "cannot open /Users/dat/docs: Operation not permitted).")
    }

    @Test func noToolChangesShares() {
        let names = VirtualMachineToolbox.allTools.map(\.name)
        #expect(!names.contains { $0.contains("share") })
    }
}
