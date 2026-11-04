import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// What vm_info and vm info say of a machine's DVD drives; no tool changes a disc (ADR-0152).
@Suite struct VirtualMachineToolboxDiscTests {
    static let machine = MachineConfiguration(
        name: "windev", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30, network: nil,
        account: GuestAccount(user: "dat"))

    static func info(_ drives: [DiscDrive]?) -> MachineInfo {
        MachineInfo(
            status: VirtualMachineStatus(id: machine.id, name: "windev", state: .running), configuration: machine,
            discDrives: drives)
    }

    @Test func namesTheDiscItsPathAndAnEmptyDrive() {
        let disc = URL(filePath: "/Users/dat/Downloads/osmdisc1.iso")
        let text = VirtualMachineToolbox.describe(
            Self.info([DiscDrive(disc: disc), DiscDrive(disc: URL(filePath: "/m/agent.iso"), isRequired: true)])
        ).description
        #expect(text.contains("Disc drive 1: osmdisc1.iso (/Users/dat/Downloads/osmdisc1.iso)"))
        #expect(text.contains("Disc drive 2: agent.iso (/m/agent.iso, OSMates' own)"))
        #expect(VirtualMachineToolbox.describe(Self.info([DiscDrive()])).description.contains("Disc drive 1: empty"))
        #expect(!VirtualMachineToolbox.describe(Self.info(nil)).description.contains("Disc drive"))
    }

    // The person's step, which no tool takes for them.
    @Test func sendsAgentsToThePersonForChangeDiscAnyway() throws {
        let action = RecoveryAction.changeDiscAnyway(machine: "windev", .eject(drive: 1, force: true))
        #expect(MCPRecovery.calls(for: action).calls.isEmpty)
        let error = ServiceError.discHeldByGuest(
            machine: "windev", disc: "osmdisc1.iso", system: .windows, change: .eject(drive: 1, force: false))
        let object = MCPRecovery.error(error.explanation)
        #expect(object["kind"]?.stringValue == "temporary")
    }
}
