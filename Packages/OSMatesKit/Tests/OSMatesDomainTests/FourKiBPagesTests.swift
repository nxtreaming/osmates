import Foundation
import OSMatesDomain
import Testing

// ADR-0193 point 7: what a Linux guest's 3D driver needs reaches the spec of each start, and an image of the machine
// carries it with the guest; absent is the Mac's 16 KiB.
@Suite struct FourKiBPagesTests {
    @Test func reachesEachStartsSpecAndTheMachinesImage() throws {
        var machine = MachineConfiguration(
            name: "debian", cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30, network: nil,
            display: DisplaySpec(width: 1280, height: 800), account: GuestAccount(user: "me"), engine: .hypervisor,
            acceleratedGraphics: true)
        let bundle = MachineBundle(library: URL(filePath: "/Machines"), id: machine.id)
        #expect(machine.spec(in: bundle).fourKiBPages == nil)

        machine.fourKiBPages = true

        let spec = machine.spec(in: bundle)
        #expect(spec.fourKiBPages == true)
        #expect(try JSONDecoder().decode(VirtualMachineSpec.self, from: JSONEncoder().encode(spec)) == spec)
        #expect(machine.forImage().fourKiBPages == true)
    }
}
