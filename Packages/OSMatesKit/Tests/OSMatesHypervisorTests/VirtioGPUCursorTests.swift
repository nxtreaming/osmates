import CoreGraphics
import Foundation
import Testing

@testable import OSMatesHypervisor

// Where the guest's cursor points, which Capture Pointer's end shows the Mac's pointer at (ADR-0113).
extension VirtioGPUTests {
    // A 64 by 48 scanout and a 64 by 64 cursor resource, id 2.
    func cursorScanout() {
        start()
        #expect(type(of: send(Self.header(0x0101) + Self.words(1, 2, 64, 48))) == 0x1100)
        let screen = Data(AML.bytes(Self.framebuffer) + AML.bytes(UInt32(64 * 48 * 4)) + AML.bytes(UInt32(0)))
        #expect(type(of: send(Self.header(0x0106) + Self.words(1, 1), extra: screen)) == 0x1100)
        #expect(type(of: send(Self.header(0x0103) + Self.words(0, 0, 64, 48, 0, 1))) == 0x1100)
        let shape = Self.framebuffer + 0x10000
        #expect(type(of: send(Self.header(0x0101) + Self.words(2, 1, 64, 64))) == 0x1100)
        let entry = Data(AML.bytes(shape) + AML.bytes(UInt32(64 * 64 * 4)) + AML.bytes(UInt32(0)))
        #expect(type(of: send(Self.header(0x0106) + Self.words(2, 1), extra: entry)) == 0x1100)
        #expect(type(of: send(Self.header(0x0105) + Self.words(0, 0, 64, 64, 0, 0, 2, 0))) == 0x1100)
    }

    // Linux sends the hot spot with UPDATE_CURSOR only; MOVE_CURSOR moves the shape's top left.
    @Test func keepsTheCursorsHotSpot() {
        cursorScanout()
        #expect(gpu.pointer == nil, "no cursor yet")

        cursor(0x0300, x: 10, y: 20, resource: 2, hotX: 3, hotY: 4)
        #expect(gpu.pointer.map { [$0.x, $0.y] } == [13, 24])
        cursor(0x0301, x: 20, y: 30, resource: 0, hotX: 0, hotY: 0)
        #expect(gpu.pointer.map { [$0.x, $0.y] } == [23, 34])
        cursor(0x0300, x: 20, y: 30, resource: 0, hotX: 0, hotY: 0)
        #expect(gpu.pointer == nil, "resource 0 hides it")
    }

    @Test func aGuestCursorOffTheScanoutIsClamped() {
        cursorScanout()
        cursor(0x0300, x: UInt32(bitPattern: -10), y: 100, resource: 2, hotX: 3, hotY: 4)
        #expect(gpu.pointer.map { [$0.x, $0.y] } == [0, 47])
        cursor(0x0301, x: 200, y: UInt32(bitPattern: -50), resource: 0, hotX: 0, hotY: 0)
        #expect(gpu.pointer.map { [$0.x, $0.y] } == [63, 0])
    }

    @Test func savedStateKeepsTheHotSpot() throws {
        cursorScanout()
        cursor(0x0300, x: 10, y: 20, resource: 2, hotX: 3, hotY: 4)
        gpu.quiesce()
        let saved = gpu.capture()
        gpu.resume()

        let restored = VirtioGPU(
            memory: memory, width: 1920, height: 1200, interruptLine: { _ in }, sendMessage: { _, _ in })
        try restored.restore(saved)

        #expect(restored.pointer.map { [$0.x, $0.y] } == [13, 24])
        guard case .gpu(var state) = saved else {
            Issue.record("not the GPU's state")
            return
        }
        state.scanouts[0].cursor?.hotX = -1
        #expect(throws: HypervisorError.self) { try restored.restore(.gpu(state)) }
    }
}
