import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesHypervisor

// ADR-0114: a Windows machine started once without its virtio GPU keeps the ramfb, the GPU's slot stays empty and the
// other devices keep theirs; it saves no memory and keeps the firmware's size.
@Suite(.timeLimit(.minutes(1))) struct HypervisorMachineBasicDisplayTests {
    let folder = FileManager.default.temporaryDirectory.appending(
        path: "HypervisorMachineBasicDisplayTests-\(UUID().uuidString)", directoryHint: .isDirectory)

    var boot: FirmwareBoot {
        FirmwareBoot(
            code: folder.appending(path: "firmware.fd"), variables: folder.appending(path: "nvram.bin"),
            processor: .standard)
    }

    func spec(system: GuestOperatingSystem = .windows, basicDisplay: Bool? = nil) -> VirtualMachineSpec {
        VirtualMachineSpec(
            name: "win", cpuCount: 1, memorySize: 64 << 20, boot: .firmware(boot), disks: [],
            display: DisplaySpec(width: 1280, height: 800), guestSystem: system, basicDisplay: basicDisplay)
    }

    func machine(system: GuestOperatingSystem = .windows, basicDisplay: Bool? = nil) throws -> HypervisorMachine {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("firmware".utf8).write(to: boot.code)
        let spec = spec(system: system, basicDisplay: basicDisplay)
        return try HypervisorMachine(
            spec: spec, boot: boot, powerSource: HypervisorEngine.PowerSource(battery: { nil }, onChange: { _ in }),
            diskImages: FakeDiskImageCopier(), serialPortID: DeviceIdentifiers.serialPort,
            consoleLogs: FakeConsoleLogs(), engineRevision: nil)
    }

    @Test func keepsTheRamfbAndSavesNoMemory() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let basic = try machine(basicDisplay: true)
        #expect(basic.ramfb != nil && basic.display != nil)
        #expect(await basic.memorySaving == .unsupported("it runs on its basic display, without its virtio GPU"))
        #expect(try await machine().memorySaving == .supported)
        do {
            _ = try await basic.resizeDisplay(0, to: DisplaySpec(width: 1024, height: 768))
            Issue.record("resized")
        } catch {
            #expect(String(describing: error).contains("the basic display, which keeps the firmware's size"))
        }
    }

    @Test func checksTheSourceOfAWindowsDisplayWithItsGPUOnly() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(try machine().checksDisplaySource)
        #expect(try !machine(basicDisplay: true).checksDisplaySource)
        #expect(try !machine(system: .linux).checksDisplaySource)
    }

    // The start gives the GPU no slot; an empty slot's configuration space reads all ones, and the network and file
    // system keep 3 and 4 past the disks.
    @Test func leavesTheGPUsSlotEmpty() throws {
        let slots = try #require(PCISlots(diskCount: 1))
        #expect(slots.gpu(of: spec()) == slots.display)
        #expect(slots.gpu(of: spec(basicDisplay: true)) == nil)
        var headless = spec()
        headless.display = nil
        #expect(slots.gpu(of: headless) == nil)
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 4096)
        defer { pointer.deallocate() }
        let memory = GuestMemory(base: 0x4000_0000, size: 1 << 20, pointer: pointer)
        let host = PCIHost(devices: [
            PCISlots.usb: XHCIController(
                memory: memory, devices: [], interruptLine: { _ in }, sendMessage: { _, _ in }, guestClock: { .zero })
        ])
        #expect(host.read(at: UInt64(slots.display) << 15, width: 4) == 0xFFFF_FFFF)
        #expect(slots.display == 3 && slots.network == 4 && slots.fileSystem == 5)
    }
}
