import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import Testing

// `vm info`, `vm_info` and `vm set` say a machine's displays, and for Windows what its display driver costs while there
// are more than one (ADR-0188).
@Suite struct VirtualMachineToolboxDisplayTests {
    static let cost =
        "Windows' display driver draws only the first display, and with more than one, that display loses its EDID "
        + "modes, 120 Hz among them."

    func info(_ machine: MachineConfiguration) -> String {
        let status = VirtualMachineStatus(id: machine.id, name: machine.name, state: .stopped)
        return VirtualMachineToolbox.describe(MachineInfo(status: status, configuration: machine)).description
    }

    func windows(displays: Int?) -> MachineConfiguration {
        var machine = MachineConfiguration(
            name: "win", operatingSystem: .windows, cpuCount: 2, memorySize: 4 << 30, diskSize: 64 << 30,
            network: nil, display: DisplaySpec(width: 1920, height: 1200), account: GuestAccount(user: "dat"))
        machine.displayCount = displays
        return machine
    }

    @Test func windowsSaysWhatItsDriverCosts() {
        #expect(info(windows(displays: 2)).contains("Displays: 2. " + Self.cost))
        #expect(!info(windows(displays: nil)).contains("Displays"))
        #expect(
            VirtualMachineToolbox.describe(displayCount: 3, guestDrawsOne: true, fromNextStart: true)
                == "Displays: 3 from the machine's next start. " + Self.cost)
        #expect(
            VirtualMachineToolbox.describe(displayCount: 1, guestDrawsOne: false, fromNextStart: true)
                == "Displays: 1 from the machine's next start.")
    }

    @Test func aGuestThatDrawsEveryDisplayHasAWindowForEach() {
        #expect(
            VirtualMachineToolbox.describe(displayCount: 2, guestDrawsOne: false)
                == "Displays: 2, each in a window of its own; screenshots name them 0 to 1.")
        var linux = windows(displays: 2)
        linux.operatingSystem = .linux
        linux.chosenEngine = .hypervisor
        #expect(info(linux).contains("Displays: 2, each in a window of its own; screenshots name them 0 to 1."))
        #expect(!info(linux).contains("Windows' display driver"))
    }
}
