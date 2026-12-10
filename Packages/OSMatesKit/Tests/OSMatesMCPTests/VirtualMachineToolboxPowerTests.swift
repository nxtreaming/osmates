import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// `vm info` and `vm_info` say whether the machine keeps the Mac awake, and what still sleeps the Mac (ADR-0109), when
// it starts at login (ADR-0123) and when it has 3D acceleration (ADR-0157).
@Suite struct VirtualMachineToolboxPowerTests {
    @Test func vmInfoSaysWhetherTheMachineKeepsTheMacAwake() {
        var machine = MachineConfiguration(
            name: "runner", operatingSystem: .linux, cpuCount: 2, memorySize: 4 << 30, diskSize: 16 << 30,
            network: nil, account: GuestAccount(user: "me"))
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
            network: nil, account: GuestAccount(user: "me"))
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

    // Only when it is on, with what it costs (ADR-0157); Vulkan on Apple Virtualization needs the guest's Linux 7.2 and
    // Mesa 26.2.4 (ADR-0223).
    @Test func saysWhenAMachineHasAcceleration() {
        var machine = MachineConfiguration(
            name: "desk", operatingSystem: .linux, cpuCount: 2, memorySize: 4 << 30, diskSize: 16 << 30,
            network: nil, display: DisplaySpec(width: 1280, height: 800), account: GuestAccount(user: "me"))
        let status = VirtualMachineStatus(id: machine.id, name: "desk", state: .stopped)
        func info() -> String {
            VirtualMachineToolbox.describe(MachineInfo(status: status, configuration: machine)).description
        }
        #expect(!info().contains("3D acceleration: "), "the displays' line alone names it, as what more needs")
        #expect(info().contains("snapshots with memory and suspend"))

        machine.acceleratedGraphics = true
        let line =
            "3D acceleration: on, OpenGL ES 3.0 on the Mac's GPU, and Vulkan with Linux 7.2 and Mesa 26.2.4 or later; "
            + "the machine can't be suspended or keep its memory in a snapshot."
        #expect(info().contains(line), "\(info())")
        #expect(!info().contains("snapshots with memory and suspend"), "the 3D line says it has none")
        #expect(VirtualMachineToolbox.describe(acceleratedGraphics: true, of: MachineDetails(machine)) == line)
        #expect(VirtualMachineToolbox.describe(acceleratedGraphics: false) == "3D acceleration: off.")
        #expect(
            VirtualMachineToolbox.describe(acceleratedGraphics: true)
                == "3D acceleration: on, OpenGL ES 3.0 and Vulkan on the Mac's GPU; the machine can't be suspended or "
                + "keep its memory in a snapshot.")
    }

    // On the engine Venus runs with any kernel, except in a run on 16 KiB pages whose driver needs 4 KiB, until OSMates
    // starts the machine again (ADR-0193 point 7).
    @Test func saysWhetherAnEngineRunHasVulkan() {
        var machine = MachineConfiguration(
            name: "desk", operatingSystem: .linux, cpuCount: 2, memorySize: 4 << 30, diskSize: 16 << 30,
            network: nil, display: DisplaySpec(width: 1280, height: 800), account: GuestAccount(user: "me"),
            engine: .hypervisor, acceleratedGraphics: true)
        func info(_ state: VirtualMachineState = .stopped, thisRun: Bool? = nil) -> String {
            var info = MachineInfo(
                status: VirtualMachineStatus(id: machine.id, name: "desk", state: state), configuration: machine)
            info.fourKiBPagesThisRun = thisRun
            return VirtualMachineToolbox.describe(info).description
        }
        let both = VirtualMachineToolbox.linuxAcceleratedGraphics
        #expect(info().contains(both), "\(info())")
        #expect(info(.running, thisRun: false).contains(both), "a driver with blob alignment")

        machine.fourKiBPages = true
        #expect(info().contains(both), "the next start has its pages")
        #expect(info(.running, thisRun: true).contains(both))
        let stale = info(.running, thisRun: false)
        #expect(
            stale.contains(
                "3D acceleration: on, OpenGL ES 3.0 on the Mac's GPU, and Vulkan once OSMates starts the machine "
                    + "again; it can't be suspended or keep its memory in a snapshot."), "\(stale)")
        #expect(!stale.contains(both))
    }

    // ADR-0193 point 7: a machine whose 3D runs on the engine says the pages its guest's addresses are mapped in; one on
    // Apple Virtualization keeps the Mac's and says nothing of them.
    @Test func saysThePagesOfAnEngineMachineWith3D() {
        var machine = MachineConfiguration(
            name: "desk", operatingSystem: .linux, cpuCount: 2, memorySize: 4 << 30, diskSize: 16 << 30,
            network: nil, display: DisplaySpec(width: 1280, height: 800), account: GuestAccount(user: "me"),
            engine: .hypervisor, acceleratedGraphics: true)
        func info() -> String {
            let status = VirtualMachineStatus(id: machine.id, name: "desk", state: .stopped)
            return VirtualMachineToolbox.describe(MachineInfo(status: status, configuration: machine)).description
        }
        #expect(
            info().contains(
                "Memory pages: 16 KiB, the Mac's. Once a 3D driver without blob alignment starts in it, as Linux's "
                    + "before 7.2, the machine gets 4 KiB pages from its next start."), "\(info())")

        machine.fourKiBPages = true
        #expect(
            info().contains(
                "Memory pages: 4 KiB. Its 3D driver takes no blob alignment and needs them for Vulkan on the Mac's GPU; "
                    + "work in the guest takes a few percent longer than with the Mac's 16 KiB."))

        // The run that recorded them keeps the Mac's pages until OSMates starts the machine again.
        func running(thisRun: Bool) -> String {
            var info = MachineInfo(
                status: VirtualMachineStatus(id: machine.id, name: "desk", state: .running), configuration: machine)
            info.fourKiBPagesThisRun = thisRun
            return VirtualMachineToolbox.describe(info).description
        }
        let stale =
            "Memory pages: 16 KiB, the Mac's, in this run, so Vulkan is off on the Mac's GPU. Its 3D driver takes no "
            + "blob alignment and needs 4 KiB pages, which the machine gets once OSMates starts it again, as "
            + "`osmates vm restart` does; a restart from inside the guest keeps these."
        #expect(running(thisRun: false).contains(stale), "\(running(thisRun: false))")
        #expect(running(thisRun: true).contains("Memory pages: 4 KiB. Its 3D driver takes no blob alignment"))
        machine.fourKiBPages = nil
        #expect(
            running(thisRun: true).contains(
                "Memory pages: 4 KiB in this run. Its 3D driver takes blob alignment, so the machine gets the Mac's "
                    + "16 KiB from its next start."))
        machine.fourKiBPages = true
        machine.acceleratedGraphics = nil
        #expect(!info().contains("Memory pages"), "without 3D the GPU has no region")
        machine.acceleratedGraphics = true
        machine.chosenEngine = nil
        #expect(!info().contains("Memory pages"), "Apple Virtualization")
    }

    // ADR-0221: a Linux machine made with 3D on a Mac on macOS 27 starts on the 2D display on an older Mac, which says
    // why; a Mac on 27 draws it with the GPU.
    @Test(.timeLimit(.minutes(1))) func saysWhyAMacBeforeMacOS27StartsLinuxOnThe2DDisplay() async throws {
        var machine = MachineConfiguration(
            name: "desk", operatingSystem: .linux, cpuCount: 2, memorySize: 4 << 30, diskSize: 16 << 30,
            network: nil, display: DisplaySpec(width: 1280, height: 800), account: GuestAccount(user: "me"))
        machine.acceleratedGraphics = true
        let store = FakeMachineStore()
        try await store.update(machine)
        let line =
            "3D acceleration: on, but the machine starts on the 2D display here. This Mac doesn't offer 3D acceleration "
            + "on Apple Virtualization, which needs macOS 27 or later."
        func text(on host: HostCapacity) async throws -> String {
            let info = try await Harness(store: store, host: host).callTool("vm_info", ["vm": "desk"])
            return (info["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined()
        }

        let older = try await text(on: .fakeOnTheFloor)
        #expect(older.contains(line), "\(older)")
        #expect(!older.contains("OpenGL ES"))
        let newer = try await text(on: .fake)
        #expect(newer.contains("3D acceleration: on, OpenGL ES 3.0 on the Mac's GPU"), "\(newer)")
        #expect(!newer.contains("2D display"))
        #expect(!older.contains("Desktops made on the OSMates engine"), "a server")

        // A desktop someone put on Apple Virtualization hears where desktops have 3D (ADR-0223).
        machine.source = ImageSource(image: "debian-13-desktop")
        try await store.update(machine)
        let desktop = try await text(on: .fakeOnTheFloor)
        #expect(desktop.contains(line + " Desktops made on the OSMates engine have it."), "\(desktop)")
    }

    // A Windows machine has 3D unless it is turned off, and its line names Direct3D and Vulkan (ADR-0193) and what a
    // save of its memory does to the GPU (ADR-0248).
    @Test func saysWhatAWindowsMachinesGPURuns() {
        var machine = MachineConfiguration(
            name: "win", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: nil, display: DisplaySpec(width: 2880, height: 1800, scale: 2), account: GuestAccount(user: "me"))
        let status = VirtualMachineStatus(id: machine.id, name: "win", state: .stopped)
        let info = VirtualMachineToolbox.describe(MachineInfo(status: status, configuration: machine)).description
        #expect(info.contains(VirtualMachineToolbox.windowsAcceleratedGraphics), "\(info)")
        #expect(
            VirtualMachineToolbox.windowsAcceleratedGraphics
                == "3D acceleration: on, Direct3D 11 and Vulkan on the Mac's GPU; a suspend or a snapshot with memory "
                + "restarts the GPU, and most open apps quit, as Windows' own apps draw with it too.")
        #expect(!info.contains("OpenGL ES") && info.contains("snapshots with memory and suspend"), "\(info)")

        MachineSettingChange.acceleratedGraphics(false).apply(to: &machine)
        let off = VirtualMachineToolbox.describe(MachineInfo(status: status, configuration: machine)).description
        #expect(!off.contains("3D acceleration"), "\(off)")
        #expect(
            VirtualMachineToolbox.describe(acceleratedGraphics: false, of: MachineDetails(machine))
                == "3D acceleration: off.")
    }

    // Where this Mac's GPU would skew the guest's surfaces, the line says why the machine starts on the 2D GPU, as for
    // a bundle from another Mac (ADR-0193, amendment of 2026-11-15).
    @Test(.timeLimit(.minutes(1))) func saysWhyThisMacStartsAWindowsMachineOnThe2DGPU() async throws {
        let machine = MachineConfiguration(
            name: "win", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: nil, display: DisplaySpec(width: 2880, height: 1800, scale: 2), account: GuestAccount(user: "me"))
        let other = LinearTextureAlignment(format: "R10G10B10A2", bytes: 8)
        let refusal = AcceleratedGraphicsError.windowsSurfaceRows(other)
        let line =
            "3D acceleration: on, but the machine starts on the 2D GPU here. This Mac's GPU aligns the rows of a "
            + "linear R10G10B10A2 texture to 8 bytes, and the Windows 3D driver aligns its surfaces' rows to 16, "
            + "so every Direct3D process that opened one would read it skewed."
        #expect(
            VirtualMachineToolbox.describe(acceleratedGraphics: true, of: MachineDetails(machine), refusal: refusal)
                == line)

        let store = FakeMachineStore()
        try await store.update(machine)
        let skewing = Harness(
            store: store,
            host: HostCapacity(
                processorCount: 10, memorySize: 32 << 30, virtualization: HostCapacity.fake.virtualization,
                engineLinearTextureAlignments: FakeLinearTextureSupport(aligning: other.format, to: 8).alignments))
        let info = try await skewing.callTool("vm_info", ["vm": "win"])
        let text = (info["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined()
        #expect(text.contains(line), "\(text)")
        #expect(!text.contains(VirtualMachineToolbox.windowsAcceleratedGraphics))

        let drawing = Harness(store: store)
        let drawn = try await drawing.callTool("vm_info", ["vm": "win"])
        let drawnText = (drawn["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined()
        #expect(drawnText.contains(VirtualMachineToolbox.windowsAcceleratedGraphics), "\(drawnText)")
    }

    // Only when it is on (ADR-0158).
    @Test func saysWhenAWatchdogRestartsTheMachine() {
        var machine = MachineConfiguration(
            name: "server", operatingSystem: .linux, cpuCount: 2, memorySize: 4 << 30, diskSize: 16 << 30,
            network: nil, account: GuestAccount(user: "me"))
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
