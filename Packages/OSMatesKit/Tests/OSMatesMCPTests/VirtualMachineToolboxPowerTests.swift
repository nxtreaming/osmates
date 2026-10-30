import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import Testing

// `vm info` and `vm_info` say whether the machine keeps the Mac awake, and what still sleeps the Mac (ADR-0109), and
// when it starts at login (ADR-0123).
@Suite struct VirtualMachineToolboxPowerTests {
    @Test func vmInfoSaysWhetherTheMachineKeepsTheMacAwake() {
        var machine = MachineConfiguration(
            name: "runner", operatingSystem: .linux, cpuCount: 2, memorySize: 4 << 30, diskSize: 16 << 30,
            network: nil, account: GuestAccount(user: "dat"))
        let status = VirtualMachineStatus(id: machine.id, name: "runner", state: .running)
        #expect(
            VirtualMachineToolbox.describe(MachineInfo(status: status, configuration: machine)).description.contains(
                "Lets the Mac sleep; the machine pauses while it sleeps."))

        machine.keepsMacAwake = true
        #expect(
            VirtualMachineToolbox.describe(MachineInfo(status: status, configuration: machine)).description.contains(
                "Keeps the Mac awake while it runs; closing a laptop's lid, the Apple menu's Sleep and a low battery "
                    + "still sleep the Mac."))
    }

    @Test func saysWhenAMachineStartsAtLogin() {
        var machine = MachineConfiguration(
            name: "runner", operatingSystem: .linux, cpuCount: 2, memorySize: 4 << 30, diskSize: 16 << 30,
            network: nil, account: GuestAccount(user: "dat"))
        let status = VirtualMachineStatus(id: machine.id, name: "runner", state: .stopped)
        let line = "Starts without a window when the person logs in to the Mac, and resumes if it was suspended."
        #expect(
            !VirtualMachineToolbox.describe(MachineInfo(status: status, configuration: machine)).description.contains(
                line))
        #expect(
            !VirtualMachineToolbox.describe(MachineInfo(status: status, configuration: machine)).description.contains(
                "login"))

        machine.startsAtLogin = true
        #expect(
            VirtualMachineToolbox.describe(MachineInfo(status: status, configuration: machine)).description.contains(
                line))
        #expect(VirtualMachineToolbox.describe(startsAtLogin: true) == line)
        #expect(VirtualMachineToolbox.describe(startsAtLogin: false) == "Doesn't start at login.")
    }
}
