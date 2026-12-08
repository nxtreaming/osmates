import Foundation
import OSMatesDomain
import OSMatesGPU
import OSMatesTesting
import Testing

@testable import OSMatesHypervisor

// The engine's 2D GPU gives a Windows display its physical size and a 5K screen's whole size, and HDR's blocks where
// the machine has it; a Linux display's EDID stays as it was (ADR-0206).
@Suite(.timeLimit(.minutes(1))) struct VirtioGPURetinaTests {
    let driver = VirtioDriver()

    func gpu(_ display: DisplaySpec, system: GuestOperatingSystem?, hdr: Bool = false) -> VirtioGPU {
        let sender = driver.interruptSender
        let gpu = VirtioGPU(
            memory: driver.memory, width: display.width, height: display.height, scale: display.scale,
            system: system, highDynamicRange: hdr, interruptLine: sender.line, sendMessage: sender.message)
        driver.attach(gpu)
        driver.start(
            features: VirtioPCIFunction.version1 | VirtioGPU.edidFeature, queueSizes: [16, 16], vectors: true)
        return gpu
    }

    func edid(of gpu: VirtioGPU) -> [UInt8] {
        let reply = VirtioGPUTests.commands(
            [VirtioGPURequests.header(0x010A) + VirtioGPURequests.words(0, 0)], responseLength: 1056, on: driver, gpu)[
                0]
        let size = Int(reply[24]) | Int(reply[25]) << 8
        return Array(reply[32..<(32 + size)])
    }

    @Test func aWindows5KDisplayGetsItsHalfAndItsSize() throws {
        let display = DisplaySpec(width: 5120, height: 2880, scale: 2)
        let gpu = gpu(display, system: .windows)
        let bytes = edid(of: gpu)
        let size = display.windowsPhysicalSize
        let expected = try #require(
            EDID(
                width: 5120, height: 2880,
                limits: DisplaySpec.limits(engine: .hypervisor, system: .windows, scale: 2),
                imageSize: EDID.ImageSize(width: size.width, height: size.height), offersHighRefresh: true))
        #expect(bytes == expected.bytes && bytes.count == 128)
        #expect(bytes[21] == 60 && bytes[22] == 34, "a 27-inch display")
    }

    @Test func hdrAddsItsBlocks() {
        let gpu = gpu(DisplaySpec(width: 1920, height: 1200), system: .windows, hdr: true)
        let bytes = edid(of: gpu)
        #expect(bytes.count == 256 && Array(bytes[128..<132]) == [0x02, 0x03, 15, 0x02])
        #expect(
            Array(bytes[132..<136]) == [0xE6, 0x06, 0x05, 0x01] && Array(bytes[139..<143]) == [0xE3, 0x05, 0x80, 0])
    }

    // A Linux display on the 2D GPU gives no size, as before (ADR-0157).
    @Test func aLinuxDisplayKeepsItsEDID() throws {
        let gpu = gpu(DisplaySpec(width: 1920, height: 1200), system: .linux)
        let expected = try #require(
            EDID(
                width: 1920, height: 1200, limits: DisplaySpec.limits(engine: .hypervisor, system: nil),
                offersHighRefresh: true))
        #expect(edid(of: gpu) == expected.bytes)
    }

    // A new preferred size carries its scale into the EDID's size, and saved state keeps it.
    @Test func theScaleFollowsAResizeAndASave() throws {
        let gpu = gpu(DisplaySpec(width: 2048, height: 1440, scale: 2), system: .windows)
        _ = gpu.setPreferredSize(width: 2048, height: 1440, scale: 1)
        #expect(edid(of: gpu)[21] == 48, "the same pixels at 109 an inch are twice as wide")
        gpu.quiesce()
        let saved = gpu.capture()
        gpu.resume()
        let restored = VirtioGPU(
            memory: driver.memory, width: 2048, height: 1440, scale: 2, system: .windows, interruptLine: { _ in },
            sendMessage: { _, _ in })
        try restored.restore(saved)
        #expect(restored.capture() == saved)
        guard case .gpu(let state) = saved else {
            Issue.record("not the GPU's state")
            return
        }
        #expect(state.scanouts.map(\.preferredScale) == [1])
    }
}
