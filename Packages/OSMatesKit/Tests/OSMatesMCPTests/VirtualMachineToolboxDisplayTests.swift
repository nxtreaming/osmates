import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import Testing

// `vm info`, `vm_info` and `vm set` say a machine's displays, for Windows what its display driver costs while there are
// more than one (ADR-0188), and for a machine of one display why it has one (ADR-0226).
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
            network: nil, display: DisplaySpec(width: 1920, height: 1200), account: GuestAccount(user: "me"))
        machine.displayCount = displays
        return machine
    }

    @Test func windowsSaysWhatItsDriverCosts() {
        #expect(info(windows(displays: 2)).contains("Displays: 2. " + Self.cost))
        #expect(info(windows(displays: nil)).contains("Displays: 1. Windows' display driver draws one display."))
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

    // A running machine's connected ports, each with its size, place and the guest's cursor (ADR-0226).
    @Test func aRunningMachineListsEachDisplay() {
        let displays = MachineDisplays(
            displays: [
                MachineDisplays.Entry(
                    display: 0, connected: true, width: 2560, height: 1600, scale: 2,
                    place: MachineDisplays.Place(
                        DesktopLayout.Display(
                            display: 0, connector: "Virtual-1", x: 0, y: 0, width: 1280, height: 800, scale: 2,
                            primary: true)),
                    guestCursor: DisplayPoint(x: 10, y: 20), takesPointer: true),
                MachineDisplays.Entry(display: 1, connected: true, takesPointer: false),
                MachineDisplays.Entry(display: 2, connected: false),
            ],
            source: .agent, units: .logical, desktop: "gnome")
        #expect(
            VirtualMachineToolbox.describe(displays) == [
                "Display 0: 2560 x 1600 at scale 2; at (0, 0), 1280 x 800 logical pixels on the guest's desktop, "
                    + "primary; the guest's cursor at (10, 20).",
                "Display 1: connected, not set up by the guest yet; no pointer.",
                "Display layout: from the guest agent.",
            ])
        let alone = MachineDisplays(
            displays: [MachineDisplays.Entry(display: 0, connected: true, takesPointer: true)]
                + (1...3).map { MachineDisplays.Entry(display: $0, connected: false) },
            source: .device)
        #expect(VirtualMachineToolbox.describe(alone).isEmpty, "one display reads as before ports")
    }

    // Linux on Apple Virtualization shows its count with 3D acceleration on a Mac of macOS 27, and keeps it otherwise
    // for when it does; the machine's info says why it shows one on this Mac.
    @Test func linuxOnAppleVirtualizationSaysWhyItShowsOne() {
        var linux = windows(displays: 3)
        linux.operatingSystem = .linux
        #expect(info(linux).contains("Displays: 1. " + OneDisplayReason.linuxWithout3D.description))
        #expect(!info(linux).contains("Displays: 3"))
        linux.acceleratedGraphics = true
        #expect(info(linux).contains("Displays: 3, each in a window of its own"))
        let status = VirtualMachineStatus(id: linux.id, name: linux.name, state: .stopped)
        var olderMac = MachineInfo(status: status, configuration: linux)
        olderMac.oneDisplay = MachineInfo.oneDisplay(of: linux, on: .floor)
        let text = VirtualMachineToolbox.describe(olderMac).description
        #expect(text.contains("Displays: 1. " + OneDisplayReason.linux3DNeedsMacOS.description))
        #expect(text.contains("which needs macOS 27 or later. The OSMates engine shows up to 4."))
    }

    @Test func aMacOSMachineSaysTheFrameworkGivesOne() {
        var mac = windows(displays: nil)
        mac.operatingSystem = .macOS
        #expect(info(mac).contains("Displays: 1. Apple Virtualization gives a macOS machine one display."))
    }
}
