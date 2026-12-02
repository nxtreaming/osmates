import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesMCP

// ADR-0114: vm_info says which driver set a Windows machine has and what installs next, a basic display and the
// firmware framebuffer; a Windows clone needs a license of its own.
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineToolboxWindowsDriverTests {
    let set = WindowsDriverSet.current

    func windows() -> MachineConfiguration {
        MachineConfiguration(
            name: "win", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: nil, display: DisplaySpec(width: 2880, height: 1800, scale: 2), account: GuestAccount(user: "me"))
    }

    func describe(_ machine: MachineConfiguration, state: VirtualMachineState = .stopped) -> String {
        VirtualMachineToolbox.describe(
            MachineInfo(
                status: VirtualMachineStatus(id: machine.id, name: machine.name, state: state),
                configuration: machine)
        ).description
    }

    @Test func namesTheDriverSetAndWhatInstallsNext() {
        var machine = windows()
        #expect(
            describe(machine).contains(
                "Windows drivers: not recorded; this app's \(set.name) installs at the next cold start, after a "
                    + "snapshot."))
        machine.windowsDrivers = .setup()
        #expect(describe(machine).contains("Windows drivers: \(set.name), since setup."))
        machine.windowsDrivers = WindowsDriverRecord(
            set: set.id, name: set.name, date: .now, snapshot: UUID(), snapshotName: "Before Windows drivers x",
            results: [
                WindowsDriverResult(item: .viogpudo, outcome: .kept),
                WindowsDriverResult(item: .winFsp, outcome: .done),
                WindowsDriverResult(item: .service, outcome: .started),
            ])
        #expect(
            describe(machine).contains(
                "after snapshot \"Before Windows drivers x\": viogpudo kept, WinFsp done, VirtIO-FS service started."))
        machine.windowsDrivers = WindowsDriverRecord(
            set: "0123456789abcdef", name: "virtio-win 0.1.285 and WinFsp 2.0", date: .now, snapshot: UUID(),
            snapshotName: "Before", results: [WindowsDriverResult(item: .viogpudo, outcome: .kept)])
        #expect(
            describe(machine).contains(
                "after snapshot \"Before\": viogpudo kept; this app's \(set.name) installs at the next cold start"))
        machine.windowsDriversUndone = set.id
        #expect(
            describe(machine).contains(
                "; this app's \(set.name) was undone by a revert and installs with "
                    + "`osmates vm start win --install-drivers`."))
        var linux = windows()
        linux.operatingSystem = .linux
        #expect(!describe(linux).contains("Windows drivers"))
    }

    @Test func saysTheBasicDisplayAndTheFirmwareFramebuffer() {
        let machine = windows()
        let status = VirtualMachineStatus(id: machine.id, name: "win", state: .running)
        let frame = FrameID(epoch: DisplayEpoch(rawValue: 1), number: 2)
        var info = MachineInfo(
            status: status, configuration: machine,
            display: DisplayState(frame: frame, width: 1024, height: 768, source: .firmware))
        #expect(!VirtualMachineToolbox.describe(info).description.contains("firmware framebuffer"), "a boot")
        info.basicDisplay = .fellBack
        #expect(
            VirtualMachineToolbox.describe(info).description.contains(
                "Display 1024 x 768 at scale 2, on the firmware framebuffer: Windows shows its basic display;"))
        info.basicDisplay = .startedWithoutGPU
        #expect(VirtualMachineToolbox.describe(info).description.contains("Basic display: this run has no virtio GPU."))
    }

    @Test func namesASnapshotBeforeWindowsDrivers() {
        let snapshot = SnapshotRecord(
            name: "x", includesMemory: false, origin: .beforeDrivers(set: set.name, at: .now),
            hardware: MachineHardware(cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30, display: nil))
        #expect(VirtualMachineToolbox.origin(of: snapshot) == "before OSMates installed Windows drivers \(set.name)")
    }

    @Test func aWindowsClonesResultSaysItNeedsItsOwnLicense() async throws {
        let store = FakeMachineStore()
        let harness = Harness(store: store)
        var source = try await harness.supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 4 << 30, diskSize: 8 << 30))
        let linux = try await harness.callTool("vm_clone", ["source": "dev", "name": "copy"])
        #expect(!text(linux).contains("license"))

        source.operatingSystem = .windows
        source.processor = .standard
        try await store.update(source)
        let clone = try await harness.callTool("vm_clone", ["source": "dev", "name": "scratch"])
        #expect(text(clone).contains("Windows sees the clone as another PC, which needs a license of its own."))
    }

    @Test func theGuideSaysWhatAgentsDoOfActivationDriversAndTheFallBack() {
        let guide = VirtualMachineToolbox.guide
        #expect(guide.contains("A clone of a Windows machine is another PC to Windows and needs its own license."))
        #expect(guide.contains("with a new set of Windows drivers installs them"))
        #expect(guide.contains("fell back to the firmware framebuffer"))
    }

    func text(_ result: JSONValue) -> String {
        (result["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
    }
}
