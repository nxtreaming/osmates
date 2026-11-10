import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import Testing

// `vm info` and `vm_info` say whether a Linux machine starts with Secure Boot; Windows and macOS say nothing of it
// (ADR-0167).
@Suite struct VirtualMachineToolboxSecureBootTests {
    static let on =
        "Secure Boot: on, with Apple's default keys; the firmware starts only a boot loader signed with a key it "
        + "trusts, and most distributions then load only signed kernel modules."

    func info(_ machine: MachineConfiguration) -> String {
        let status = VirtualMachineStatus(id: machine.id, name: machine.name, state: .stopped)
        return VirtualMachineToolbox.describe(MachineInfo(status: status, configuration: machine)).description
    }

    func machine(_ system: GuestOperatingSystem, secureBoot: Bool? = nil) -> MachineConfiguration {
        var machine = MachineConfiguration(
            name: "dev", operatingSystem: system, cpuCount: 2, memorySize: 4 << 30, diskSize: 16 << 30, network: nil,
            account: GuestAccount(user: "dat"))
        machine.secureBoot = secureBoot
        return machine
    }

    @Test func aLinuxMachineSaysOnOrOff() {
        #expect(info(machine(.linux, secureBoot: true)).contains(Self.on))
        #expect(info(machine(.linux, secureBoot: false)).contains("Secure Boot: off."))
        #expect(info(machine(.linux)).contains("Secure Boot: off."), "absent reads as off")
        #expect(VirtualMachineToolbox.describe(secureBoot: true) == Self.on)
        #expect(VirtualMachineToolbox.describe(secureBoot: nil) == "Secure Boot: off.")
    }

    @Test func windowsAndMacOSSayNothing() {
        #expect(!info(machine(.windows)).contains("Secure Boot"))
        #expect(!info(machine(.macOS)).contains("Secure Boot"))
    }
}
