import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesHypervisor

// The machine compares an input's frame once more in the read whose size scales the points (ADR-0108).
@Suite(.timeLimit(.minutes(1))) struct HypervisorMachineFrameTests {
    let folder = FileManager.default.temporaryDirectory.appending(
        path: "HypervisorMachineFrameTests-\(UUID().uuidString)", directoryHint: .isDirectory)

    func machine() throws -> HypervisorMachine {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let firmware = folder.appending(path: "firmware.fd")
        try Data("firmware".utf8).write(to: firmware)
        let boot = FirmwareBoot(code: firmware, variables: folder.appending(path: "nvram.bin"), processor: .standard)
        let spec = VirtualMachineSpec(
            name: "win", cpuCount: 1, memorySize: 64 << 20, boot: .firmware(boot), disks: [],
            display: DisplaySpec(width: 1280, height: 800), guestSystem: .windows)
        return try HypervisorMachine(
            spec: spec, boot: boot, powerSource: HypervisorEngine.PowerSource(battery: { nil }, onChange: { _ in }),
            diskImages: FakeDiskImageCopier(), serialPortID: DeviceIdentifiers.serialPort,
            consoleLogs: FakeConsoleLogs(), engineRevision: nil)
    }

    @Test func aFrameFromBeforeAGuestRestartIsRefusedAtTheSameSize() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let machine = try machine()
        let frame = try await machine.displayState().frame
        machine.display?.guestRestarted()

        await #expect(throws: InputError.frameOutdated(frame, width: 1280, height: 800, isResizing: false)) {
            try await machine.perform([.move(to: DisplayPoint(x: 10, y: 10))], shown: frame)
        }
    }
}
