import Foundation
import OSMatesDomain
import Testing

@Suite struct MachineSettingChangeTests {
    @Test func appliesClipboardToConfigurationAndSpec() throws {
        var machine = MachineConfiguration(
            name: "win", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: nil, account: GuestAccount(user: "dat"))
        var spec = machine.spec(in: MachineBundle(library: URL(filePath: "/Machines"), id: machine.id))
        let change = MachineSettingChange.clipboard(.toMac)

        try change.validate(for: .windows)
        change.apply(to: &machine)
        change.apply(to: &spec)

        #expect(machine.clipboard == .toMac && spec.clipboard == .toMac)
        #expect(change.description == "clipboard to-mac")
    }

    @Test(arguments: [GuestOperatingSystem.linux, .macOS])
    func refusesSharingOnOtherGuests(system: GuestOperatingSystem) throws {
        #expect(throws: ClipboardError.notOnThisGuest(system)) {
            try MachineSettingChange.clipboard(.both).validate(for: system)
        }
        try MachineSettingChange.clipboard(.off).validate(for: system)
        #expect(throws: ClipboardError.notOnThisGuest(nil)) {
            try MachineSettingChange.clipboard(.toGuest).validate(for: nil)
        }
    }
}
