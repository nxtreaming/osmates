import CoreGraphics
import Foundation
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesHypervisor

// Where the guest's cursor points, which Capture Pointer's end shows the Mac's pointer at (ADR-0113).
extension VirtioGPUTests {
    // A 64 by 48 scanout and a 64 by 64 cursor resource, id 2.
    func cursorScanout() {
        start()
        #expect(type(of: send(VirtioGPURequests.header(0x0101) + VirtioGPURequests.words(1, 2, 64, 48))) == 0x1100)
        let screen = Data(AML.bytes(Self.framebuffer) + AML.bytes(UInt32(64 * 48 * 4)) + AML.bytes(UInt32(0)))
        #expect(
            type(of: send(VirtioGPURequests.header(0x0106) + VirtioGPURequests.words(1, 1), extra: screen)) == 0x1100)
        #expect(
            type(of: send(VirtioGPURequests.header(0x0103) + VirtioGPURequests.words(0, 0, 64, 48, 0, 1))) == 0x1100)
        let shape = Self.framebuffer + 0x10000
        #expect(type(of: send(VirtioGPURequests.header(0x0101) + VirtioGPURequests.words(2, 1, 64, 64))) == 0x1100)
        let entry = Data(AML.bytes(shape) + AML.bytes(UInt32(64 * 64 * 4)) + AML.bytes(UInt32(0)))
        #expect(
            type(of: send(VirtioGPURequests.header(0x0106) + VirtioGPURequests.words(2, 1), extra: entry)) == 0x1100)
        #expect(
            type(of: send(VirtioGPURequests.header(0x0105) + VirtioGPURequests.words(0, 0, 64, 64, 0, 0, 2, 0)))
                == 0x1100)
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

    // A frame without the cursor changes with the guest's pictures, not with its cursor (ADR-0249 point 7).
    @Test func cursorMovesAreNoNewPicture() {
        cursorScanout()
        let (frames, pictures) = (gpu.frameCount, gpu.pictureCount)
        cursor(0x0300, x: 10, y: 20, resource: 2, hotX: 3, hotY: 4)
        cursor(0x0301, x: 20, y: 30, resource: 0, hotX: 0, hotY: 0)
        #expect(gpu.frameCount == frames + 2 && gpu.pictureCount == pictures)
        #expect(
            type(of: send(VirtioGPURequests.header(0x0104) + VirtioGPURequests.words(0, 0, 64, 48, 1, 0))) == 0x1100)
        #expect(gpu.frameCount == frames + 3 && gpu.pictureCount == pictures + 1)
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

    // The Mac's pointer wears each shape the guest sets, and the window's frame leaves it out while it does
    // (ADR-0226).
    @Test func eachShapeGoesToTheMacsPointerAndTheWindowCanLeaveItOut() throws {
        cursorScanout()
        memory.write(Data(repeating: 0xFF, count: 64 * 64 * 4), at: Self.framebuffer + 0x10000)
        #expect(
            type(of: send(VirtioGPURequests.header(0x0105) + VirtioGPURequests.words(0, 0, 64, 64, 0, 0, 2, 0)))
                == 0x1100)
        cursor(0x0300, x: 0, y: 0, resource: 2, hotX: 3, hotY: 4)
        cursor(0x0301, x: 8, y: 8, resource: 0, hotX: 0, hotY: 0)
        let shapes = signals.cursors.withLock { $0 }
        #expect(shapes.map(\.scanout) == [0] && shapes.map(\.hot) == [[3, 4]], "a move gives no shape")
        let drawn = Self.pixels(of: try #require(gpu.image(of: 0)))
        let bare = Self.pixels(of: try #require(gpu.image(of: 0, cursor: false)))
        #expect(drawn != bare, "screenshots keep the cursor drawn in")
        #expect(bare.enumerated().allSatisfy { $0.offset % 4 == 3 || $0.element == 0 }, "the black frame alone")
        cursor(0x0300, x: 0, y: 0, resource: 0, hotX: 0, hotY: 0)
        #expect(signals.cursors.withLock { $0 }.last.map { [$0.scanout] + ($0.hot ?? []) } == [0], "hidden")
    }

    @Test func aResetAndARestoreTellTheShapes() throws {
        cursorScanout()
        cursor(0x0300, x: 10, y: 20, resource: 2, hotX: 3, hotY: 4)
        gpu.quiesce()
        let saved = gpu.capture()
        gpu.resume()
        let restoredShapes = Mutex<[[Int]?]>([])
        let restored = VirtioGPU(
            memory: memory, width: 1920, height: 1200,
            cursorChanged: { _, shape in restoredShapes.withLock { $0.append(shape.map { [$0.hotX, $0.hotY] }) } },
            interruptLine: { _ in }, sendMessage: { _, _ in })
        try restored.restore(saved)
        #expect(restoredShapes.withLock { $0 } == [[3, 4]])
        setCommon(0x14, 0, width: 1)
        #expect(signals.cursors.withLock { $0 }.last?.hot == nil, "the driver's reset hides it")
    }

    // Linux makes a cursor's buffer B8G8R8X8, its fourth byte the cursor's alpha: a clear pixel shows the frame.
    @Test func aCursorWithoutAlphaInItsFormatKeepsItsAlpha() throws {
        start()
        #expect(type(of: send(VirtioGPURequests.header(0x0101) + VirtioGPURequests.words(1, 2, 64, 48))) == 0x1100)
        let screen = Data(AML.bytes(Self.framebuffer) + AML.bytes(UInt32(64 * 48 * 4)) + AML.bytes(UInt32(0)))
        #expect(
            type(of: send(VirtioGPURequests.header(0x0106) + VirtioGPURequests.words(1, 1), extra: screen)) == 0x1100)
        #expect(
            type(of: send(VirtioGPURequests.header(0x0103) + VirtioGPURequests.words(0, 0, 64, 48, 0, 1))) == 0x1100)
        let shape = Self.framebuffer + 0x10000
        var pixels = Data(count: 64 * 64 * 4)
        pixels[0] = 0xFF
        pixels[3] = 0xFF
        memory.write(pixels, at: shape)
        #expect(type(of: send(VirtioGPURequests.header(0x0101) + VirtioGPURequests.words(2, 2, 64, 64))) == 0x1100)
        let entry = Data(AML.bytes(shape) + AML.bytes(UInt32(64 * 64 * 4)) + AML.bytes(UInt32(0)))
        #expect(
            type(of: send(VirtioGPURequests.header(0x0106) + VirtioGPURequests.words(2, 1), extra: entry)) == 0x1100)
        #expect(
            type(of: send(VirtioGPURequests.header(0x0105) + VirtioGPURequests.words(0, 0, 64, 64, 0, 0, 2, 0)))
                == 0x1100)
        memory.write(Data(repeating: 0xFF, count: 64 * 48 * 4), at: Self.framebuffer)
        #expect(
            type(of: send(VirtioGPURequests.header(0x0105) + VirtioGPURequests.words(0, 0, 64, 48, 0, 0, 1, 0)))
                == 0x1100)
        cursor(0x0300, x: 0, y: 0, resource: 2, hotX: 0, hotY: 0)
        let drawn = Self.pixels(of: try #require(gpu.image(of: 0)))
        #expect(Array(drawn[0..<3]) == [0, 0, 255], "the cursor's one opaque pixel, blue")
        #expect(Array(drawn[4..<7]) == [255, 255, 255], "its clear ones show the white frame")
    }
}
