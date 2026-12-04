import AppKit
import CoreGraphics
import Foundation
import OSMatesExpectations
import OSMatesGPU
import OSMatesTesting
import Testing

@testable import OSMatesScanout

// The Mac's pointer wears the guest's cursor at the guest's own size in the picture, and the frames leave the cursor
// out only while it does (ADR-0226).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct GuestCursorTests {
    static func image(_ width: Int, _ height: Int) -> CGImage {
        let pixels = GPUPixels(bytes: Data(repeating: 0x80, count: width * height * 4), width: width, height: height)
        return GuestCursorShape.image(of: pixels)!
    }

    static func shape(_ width: Int = 64, _ height: Int = 64, hotX: Int = 4, hotY: Int = 6, serial: UInt64 = 1)
        -> GuestCursorShape
    {
        GuestCursorShape(image: image(width, height), hotX: hotX, hotY: hotY, serial: serial)
    }

    // A display at scale 1 on a screen of 1, at scale 2 on a Retina screen, and a window that shows its display at a
    // quarter of its pixels.
    @Test func theCursorIsTheGuestsSizeInThePicture() {
        let shape = Self.shape(hotX: 4, hotY: 6)
        let one = GuestCursor.points(of: shape, pixelsPerPoint: 1)
        #expect(one.size == CGSize(width: 64, height: 64) && one.hotSpot == CGPoint(x: 4, y: 6))
        let two = GuestCursor.points(of: shape, pixelsPerPoint: 2)
        #expect(two.size == CGSize(width: 32, height: 32) && two.hotSpot == CGPoint(x: 2, y: 3))
        let scaledDown = GuestCursor.points(of: shape, pixelsPerPoint: 4)
        #expect(scaledDown.size == CGSize(width: 16, height: 16) && scaledDown.hotSpot == CGPoint(x: 1, y: 1.5))
        let cursor = GuestCursor.cursor(of: shape, pixelsPerPoint: 2)
        #expect(cursor.image.size == NSSize(width: 32, height: 32) && cursor.hotSpot == NSPoint(x: 2, y: 3))
        let image = cursor.image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #expect(image?.width == 64, "the image keeps the guest's pixels")
    }

    @Test func aHotSpotPastTheShapeStaysOnIt() {
        let points = GuestCursor.points(of: Self.shape(32, 32, hotX: 90, hotY: -3), pixelsPerPoint: 1)
        #expect(points.hotSpot == CGPoint(x: 31, y: 0))
        #expect(GuestCursor.points(of: Self.shape(), pixelsPerPoint: 0).size == CGSize(width: 64, height: 64))
    }

    @Test func thePointerWearsTheShapeAndTheFramesLeaveItOutOverThePicture() {
        let shape = Self.shape()
        let look = { (inside: Bool) in
            GuestCursor.look(
                shape: shape, takesPointer: true, agentDrives: false, holdsPointer: false, pointerInside: inside)
        }
        #expect(look(true) == GuestCursor.Look(pointer: .guest(shape), drawsCursorIn: false))
        #expect(look(false).drawsCursorIn, "the Mac's pointer is elsewhere")
    }

    @Test func captureAnAgentAndADisplayWithoutThePointerDrawTheCursorIn() {
        let shape = Self.shape()
        let held = GuestCursor.look(
            shape: shape, takesPointer: true, agentDrives: false, holdsPointer: true, pointerInside: true)
        #expect(held == GuestCursor.Look(pointer: .hidden, drawsCursorIn: true), "Capture Pointer hides the Mac's")
        let agent = GuestCursor.look(
            shape: shape, takesPointer: true, agentDrives: true, holdsPointer: false, pointerInside: true)
        #expect(agent == GuestCursor.Look(pointer: .arrow, drawsCursorIn: true), "an agent drives")
        let waits = GuestCursor.look(
            shape: shape, takesPointer: false, agentDrives: false, holdsPointer: false, pointerInside: true)
        #expect(waits == GuestCursor.Look(pointer: .arrow, drawsCursorIn: true), "no pointer through the display yet")
        let none = GuestCursor.look(
            shape: nil, takesPointer: true, agentDrives: false, holdsPointer: false, pointerInside: true)
        #expect(none == GuestCursor.Look(pointer: .hidden, drawsCursorIn: true), "the guest draws its own or hides it")
    }

    // The latest shape set on any port, while some port shows one: Linux sets the next output's cursor plane before it
    // turns the last one's off.
    @Test func theMachinesShapeIsTheLatestOnAnyPortWhileOneShows() {
        let shapes = GuestCursorShapes()
        let seen = Seen()
        let token = shapes.watch { seen.add($0?.serial) }
        shapes.set(Self.image(64, 64), hotX: 0, hotY: 0, on: 0)
        shapes.set(Self.image(64, 64), hotX: 3, hotY: 3, on: 1)
        shapes.hide(on: 0)
        #expect(shapes.shape?.serial == 2 && shapes.shape?.hotX == 3, "port 1's, which still shows")
        shapes.hide(on: 1)
        #expect(shapes.shape == nil)
        shapes.set(Self.image(32, 32), hotX: 1, hotY: 1, on: 2)
        shapes.hideAll()
        #expect(shapes.shape == nil)
        #expect(seen.values == [nil, 1, 2, nil, 3, nil], "each change once, the hide of port 0 none")
        shapes.set(Self.image(32, 32), hotX: 1, hotY: 1, on: 1)
        shapes.set(Self.image(32, 32), hotX: 1, hotY: 1, on: 2)
        #expect(seen.values == [nil, 1, 2, nil, 3, nil, 3], "the same pixels and hot spot are the same shape")
        shapes.stopWatching(token)
        shapes.set(Self.image(16, 16), hotX: 1, hotY: 1, on: 0)
        #expect(seen.values.count == 7)
    }

    @Test func aRenderersReadIsAnImageOfItsPixels() throws {
        let pixels = GPUPixels(
            bytes: Data([0x10, 0x20, 0x30, 0x80] + [UInt8](repeating: 0, count: 12)), width: 2, height: 2)
        let image = try #require(GuestCursorShape.image(of: pixels))
        #expect(image.width == 2 && image.height == 2 && image.alphaInfo == .premultipliedFirst)
        #expect(GuestCursorShape.image(of: GPUPixels(bytes: Data(), width: 2, height: 2)) == nil)
    }
}

private final class Seen: @unchecked Sendable {
    // Watchers run on the caller's thread, the test's alone here.
    private(set) var values: [UInt64?] = []

    func add(_ value: UInt64?) {
        values.append(value)
    }
}

// The window's frames leave the guest's cursor out while the Mac's pointer wears it, and a change of that presents
// again (ADR-0226).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct ScanoutPresenterCursorTests {
    @Test func aPresentDrawsTheCursorInUnlessThePointerWearsIt() async throws {
        let source = FakeScanoutSource()
        let layer = FakeScanoutLayer(device: source.metalDevice)
        layer.drawableSize = CGSize(width: 640, height: 480)
        let presenter = ScanoutPresenter(source: source, layer: layer)
        presenter.tick()
        try await eventually(every: .milliseconds(5)) { presenter.presented == 1 }
        presenter.drawsCursor = false
        #expect(presenter.isPresenting, "the same frame without the cursor is due")
        presenter.tick()
        try await eventually(every: .milliseconds(5)) { presenter.presented == 2 }
        presenter.drawsCursor = true
        presenter.tick()
        try await eventually(every: .milliseconds(5)) { presenter.presented == 3 }
        #expect(source.current.presentedCursors == [true, false, true])
    }
}
