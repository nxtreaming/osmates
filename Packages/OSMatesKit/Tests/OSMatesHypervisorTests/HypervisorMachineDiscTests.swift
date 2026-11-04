import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesHypervisor

// The drives alone hold the discs a machine starts with, so that an ejected one closes (ADR-0152).
@Suite(.timeLimit(.minutes(1))) struct HypervisorMachineDiscTests {
    let folder = FileManager.default.temporaryDirectory.appending(
        path: "HypervisorMachineDiscTests-\(UUID().uuidString)", directoryHint: .isDirectory)

    func machine(drives: [DiscDrive], discs: [OpenedDisc?]) throws -> HypervisorMachine {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let firmware = folder.appending(path: "firmware.fd")
        try Data("firmware".utf8).write(to: firmware)
        let boot = FirmwareBoot(code: firmware, variables: folder.appending(path: "nvram.bin"), processor: .standard)
        var spec = VirtualMachineSpec(
            name: "win", cpuCount: 1, memorySize: 64 << 20, boot: .firmware(boot), disks: [], guestSystem: .windows)
        spec.discDrives = drives
        return try HypervisorMachine(
            spec: spec, boot: boot, powerSource: HypervisorEngine.PowerSource(battery: { nil }, onChange: { _ in }),
            diskImages: FakeDiskImageCopier(), serialPortID: DeviceIdentifiers.serialPort,
            consoleLogs: FakeConsoleLogs(), engineRevision: nil, discs: discs)
    }

    @Test func anEjectedStartDiscIsHeldByNothing() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = try TestDiscs.image(blocks: 8)
        defer { try? FileManager.default.removeItem(at: image) }
        weak var opened: OpenedDisc?
        let machine: HypervisorMachine
        do {
            let disc = try TestDiscs.open(image)
            opened = disc
            machine = try self.machine(drives: [DiscDrive(disc: image)], discs: [disc])
        }
        #expect(opened != nil, "its drive holds it")
        #expect(machine.drives.first?.eject(force: true) == .ejected)
        #expect(opened == nil)
    }

    @Test func aRequiredDriveWithoutItsDiscIsNotMade() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(throws: HypervisorError.self) {
            _ = try machine(drives: [DiscDrive(disc: URL(filePath: "/x/agent.iso"), isRequired: true)], discs: [nil])
        }
    }
}
