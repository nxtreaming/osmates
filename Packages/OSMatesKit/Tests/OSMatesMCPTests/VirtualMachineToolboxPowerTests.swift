import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import Testing

// `vm info` and `vm_info` say whether the machine keeps the Mac awake, and what still sleeps the Mac (ADR-0109), when
// it starts at login (ADR-0123) and when it has 3D acceleration (ADR-0157).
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

    // Only when it is on, with what it costs (ADR-0157).
    @Test func saysWhenAMachineHasAcceleration() {
        var machine = MachineConfiguration(
            name: "desk", operatingSystem: .linux, cpuCount: 2, memorySize: 4 << 30, diskSize: 16 << 30,
            network: nil, display: DisplaySpec(width: 1280, height: 800), account: GuestAccount(user: "dat"))
        let status = VirtualMachineStatus(id: machine.id, name: "desk", state: .stopped)
        func info() -> String {
            VirtualMachineToolbox.describe(MachineInfo(status: status, configuration: machine)).description
        }
        #expect(!info().contains("3D acceleration"))
        #expect(info().contains("snapshots with memory and suspend"))

        machine.acceleratedGraphics = true
        let line =
            "3D acceleration: on, OpenGL ES 3.0 on the Mac's GPU; the machine can't be suspended or keep its memory "
            + "in a snapshot."
        #expect(info().contains(line))
        #expect(!info().contains("snapshots with memory and suspend"), "the 3D line says it has none")
        #expect(VirtualMachineToolbox.describe(acceleratedGraphics: true) == line)
        #expect(VirtualMachineToolbox.describe(acceleratedGraphics: false) == "3D acceleration: off.")
        #expect(VirtualMachineToolbox.describe(acceleratedGraphics: true, of: MachineDetails(machine)) == line)
    }

    // What a Release build says of a Windows clone a Debug build gave 3D, through a machine no build takes it on.
    @Test func saysAMachineThatDoesNotTakeItWontStart() {
        var base = MachineConfiguration(
            name: "winbase", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: nil, display: DisplaySpec(width: 2880, height: 1800, scale: 2), account: GuestAccount(user: "dat"))
        base.acceleratedGraphics = true
        let status = VirtualMachineStatus(id: base.id, name: "winbase", state: .stopped)
        let info = VirtualMachineToolbox.describe(MachineInfo(status: status, configuration: base)).description
        #expect(
            info.contains(
                "3D acceleration: on, from a Debug build; this build won't start the machine until a Debug build turns "
                    + "3D off."))
        #expect(!info.contains("OpenGL ES") && !info.contains("Debug builds only"))
    }

    #if DEBUG
        // A test-signed driver's GPU, not OpenGL ES (ADR-0193, amendment of 2026-11-14).
        @Test func saysWhatAWindowsClonesGPUIsFor() {
            var clone = MachineConfiguration(
                name: "gpu3d-dev", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
                network: nil, display: DisplaySpec(width: 2880, height: 1800, scale: 2),
                account: GuestAccount(user: "dat"), origin: MachineOrigin(machine: VirtualMachineID(), name: "winbase"))
            clone.acceleratedGraphics = true
            let status = VirtualMachineStatus(id: clone.id, name: "gpu3d-dev", state: .stopped)
            let info = VirtualMachineToolbox.describe(MachineInfo(status: status, configuration: clone)).description
            #expect(info.contains(DeveloperAcceleratedGraphics.description))
            #expect(!info.contains("OpenGL ES") && !info.contains("snapshots with memory and suspend"))
            #expect(
                VirtualMachineToolbox.describe(acceleratedGraphics: false, of: MachineDetails(clone))
                    == "3D acceleration: off.")
        }
    #endif

    // Only when it is on (ADR-0158).
    @Test func saysWhenAWatchdogRestartsTheMachine() {
        var machine = MachineConfiguration(
            name: "server", operatingSystem: .linux, cpuCount: 2, memorySize: 4 << 30, diskSize: 16 << 30,
            network: nil, account: GuestAccount(user: "dat"))
        let status = VirtualMachineStatus(id: machine.id, name: "server", state: .running)
        func info() -> String {
            VirtualMachineToolbox.describe(MachineInfo(status: status, configuration: machine)).description
        }
        #expect(!info().contains("guest agent doesn't answer"))

        machine.watchdog = true
        let line =
            "Restarts when its guest agent doesn't answer for 3 minutes while it runs and the Mac is awake, at most 3 "
            + "times an hour; the fourth time it stays stopped and the person is notified."
        #expect(info().contains(line))
        #expect(VirtualMachineToolbox.describe(watchdog: true) == line)
        #expect(
            VirtualMachineToolbox.describe(watchdog: false) == "Doesn't restart when its guest agent stops answering.")
    }
}
