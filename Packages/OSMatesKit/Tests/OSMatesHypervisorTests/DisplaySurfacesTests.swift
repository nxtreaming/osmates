import CoreGraphics
import CoreVideo
import Foundation
import IOSurface
import OSMatesDomain
import OSMatesExpectations
import OSMatesGPU
import OSMatesScanout
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesHypervisor

// ADR-0249 point 7: three surfaces at the display's size, each filled again only once every reader let it go.
@Suite struct SurfaceRingTests {
    // Fills the next free slot with `number`, or nil when none is.
    static func fill(_ ring: inout SurfaceRing, number: UInt64, width: Int = 64, height: Int = 32) -> Int? {
        guard let slot = ring.free(width: width, height: height) else { return nil }
        ring.filled(slot, number: number)
        return slot
    }

    @Test func fillsTheNextSurfaceNobodyHolds() {
        var ring = SurfaceRing()
        let first = ring.addReader()
        let second = ring.addReader()
        let filled = (1...3).map { Self.fill(&ring, number: UInt64($0)) }
        #expect(filled == [0, 1, 2])
        var free = ring.free(width: 64, height: 32)
        #expect(free == nil, "every surface is held")
        let surface = ring.slots[0].surface
        var freed = ring.release(slot: 0, number: 1, surface: surface, reader: first)
        #expect(!freed)
        free = ring.free(width: 64, height: 32)
        #expect(free == nil, "one reader still holds it")
        freed = ring.release(slot: 0, number: 1, surface: surface, reader: second)
        #expect(freed)
        free = ring.free(width: 64, height: 32)
        #expect(free == 0)
    }

    @Test func aReleaseOfAnOlderFrameChangesNothing() throws {
        var ring = SurfaceRing()
        let reader = ring.addReader()
        let filled = Self.fill(&ring, number: 4)
        let slot = try #require(filled)
        let surface = ring.slots[slot].surface
        let older = ring.release(slot: slot, number: 3, surface: surface, reader: reader)
        let elsewhere = ring.release(slot: 7, number: 4, surface: surface, reader: reader)
        #expect(!older && !elsewhere)
        #expect(ring.slots[slot].holders == [reader])
    }

    @Test func aReaderThatLeavesHoldsNothing() {
        var ring = SurfaceRing()
        let reader = ring.addReader()
        for number in 1...3 {
            _ = Self.fill(&ring, number: UInt64(number))
        }
        let later = ring.addReader()
        let slots = ring.slots
        #expect(slots.allSatisfy { !$0.holders.contains(later) }, "a reader that comes later holds nothing")
        ring.removeReader(reader)
        let after = ring.slots
        #expect(after.allSatisfy { $0.holders.isEmpty })
        let free = ring.free(width: 64, height: 32)
        #expect(free == 0)
    }

    @Test func aFrameWithoutReadersHoldsNothing() {
        var ring = SurfaceRing()
        let filled = (1...5).map { Self.fill(&ring, number: UInt64($0)) }
        #expect(filled == [0, 1, 2, 0, 1])
    }

    @Test func anotherSizeMakesNewSurfaces() throws {
        var ring = SurfaceRing()
        _ = ring.addReader()
        let filled = Self.fill(&ring, number: 1)
        #expect(filled == 0)
        let old = ring.slots.map(\.surface)
        #expect(old.allSatisfy { $0.width == 64 && $0.height == 32 && $0.bytesPerRow >= 256 })
        #expect(old.allSatisfy { $0.pixelFormat == kCVPixelFormatType_32BGRA })
        let slot = ring.free(width: 128, height: 48)
        #expect(slot == 0, "a held surface of the old size holds nothing")
        let slots = ring.slots
        #expect(ring.width == 128 && ring.height == 48)
        #expect(zip(old, slots).allSatisfy { $0 !== $1.surface && $1.surface.width == 128 })
        #expect(slots.allSatisfy { $0.holders.isEmpty })
    }

    @Test func theSurfaceTheGPUDrawsIntoIsNotFree() throws {
        var ring = SurfaceRing()
        let free = ring.free(width: 64, height: 32)
        let slot = try #require(free)
        ring.filling = slot
        let next = ring.free(width: 64, height: 32)
        #expect(next == 1)
        let resized = ring.free(width: 128, height: 32)
        #expect(resized == nil, "no new surfaces while the GPU draws")
    }
}

@Suite struct SurfaceCopyTests {
    // Four pixels of B, G, R and an X byte the guest left at 0, as viogpudo's B8G8R8X8.
    static func image(width: Int = 2, height: Int = 2) -> CGImage? {
        var bytes: [UInt8] = []
        for index in 0..<width * height {
            bytes += [UInt8(index * 10), UInt8(index * 20 + 1), UInt8(index * 30 + 2), 0]
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(
                rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    @Test func copiesTheImagesPixelsOpaque() throws {
        let image = try #require(Self.image())
        let surface = try #require(SurfaceRing.surface(width: 2, height: 2))
        #expect(FrameSurfaces.copy(image, into: surface))
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        let base = surface.baseAddress.assumingMemoryBound(to: UInt8.self)
        for y in 0..<2 {
            for x in 0..<2 {
                let index = y * 2 + x
                let pixel = (0..<4).map { base[y * surface.bytesPerRow + x * 4 + $0] }
                #expect(pixel == [UInt8(index * 10), UInt8(index * 20 + 1), UInt8(index * 30 + 2), 0xFF])
            }
        }
    }

    @Test func copiesNothingOfAnotherSize() throws {
        let image = try #require(Self.image(width: 4, height: 2))
        let surface = try #require(SurfaceRing.surface(width: 2, height: 2))
        #expect(!FrameSurfaces.copy(image, into: surface))
    }
}

// Each watcher of the display wakes once per frame it has not taken, beside the window's view.
extension MachineDisplayTests {
    @Test func watchersEachWakeOnce() {
        let wakes = Mutex((window: 0, watcher: 0))
        display.onChange { wakes.withLock { $0.window += 1 } }
        let watcher = display.addWatcher { wakes.withLock { $0.watcher += 1 } }

        display.changed()
        display.changed()
        #expect(wakes.withLock { $0 } == (1, 1))
        #expect(display.takeWake(of: watcher))
        #expect(!display.takeWake(of: watcher))
        display.changed()
        #expect(wakes.withLock { $0 } == (1, 2), "the window's view has not taken its wake")
        #expect(display.takeWake())

        display.removeWatcher(watcher)
        display.removeWatcher(watcher)
        display.changed()
        #expect(wakes.withLock { $0 } == (2, 2))
        #expect(!display.takeWake(of: watcher))
    }
}

// The 2D GPU's frames copied into surfaces, and an accelerated GPU's presented into them, without the cursor.
@MainActor @Suite(.timeLimit(.minutes(1))) struct FrameSurfacesTests {
    // A scanout whose cursor moves apart from its pictures.
    final class Scanout: PresentedDisplay {
        let frames = Mutex((all: 0, pictures: 0))
        let size: (width: Int, height: Int)? = (64, 32)
        let isDrawn = true
        var drawnSize: (width: Int, height: Int)? { size }
        var frameCount: Int { frames.withLock { $0.all } }
        var pictureCount: Int { frames.withLock { $0.pictures } }
        let cursors = Mutex<[Bool]>([])

        func image() -> CGImage? { image(cursor: true) }

        func image(cursor: Bool) -> CGImage? {
            cursors.withLock { $0.append(cursor) }
            return CGContext(
                data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)?
                .makeImage()
        }
    }

    let scanout = Scanout()
    let display = MachineDisplay(ramfb: nil)
    // The frames handed out, in order.
    final class Received {
        var frames: [DisplaySurfaceFrame] = []
    }

    let received = Received()

    init() {
        display.attach(scanout)
        display.gpuPresented(width: 64, height: 32, isDrawn: true)
    }

    func start(_ surfaces: FrameSurfaces) {
        let received = received
        surfaces.start { frame in received.frames.append(frame) }
    }

    func draw(picture: Bool = true) {
        scanout.frames.withLock { frames in
            frames.all += 1
            frames.pictures += picture ? 1 : 0
        }
        display.changed()
    }

    @Test func fillsASurfaceForEachNewPicture() async throws {
        let surfaces = FrameSurfaces(display: display)
        let reader = surfaces.addReader()
        start(surfaces)
        #expect(received.frames.map(\.number) == [1], "the frame it shows now")
        let first = try #require(received.frames.first)
        #expect(first.width == 64 && first.height == 32 && first.surface.width == 64)
        #expect(scanout.cursors.withLock { $0 } == [false])

        draw()
        try await eventually(every: .milliseconds(5)) { received.frames.count == 2 }
        draw(picture: false)
        draw(picture: false)
        try await Task.sleep(for: .milliseconds(50))
        #expect(received.frames.count == 2, "a cursor's move is nothing new without the cursor")

        draw()
        try await eventually(every: .milliseconds(5)) { received.frames.count == 3 }
        #expect(received.frames.map(\.slot) == [0, 1, 2])
        draw()
        try await Task.sleep(for: .milliseconds(50))
        #expect(received.frames.count == 3, "every surface is held")

        surfaces.release(first, reader: reader)
        try await eventually(every: .milliseconds(5)) { received.frames.count == 4 }
        let fourth = try #require(received.frames.last)
        #expect(fourth.slot == 0 && fourth.surface === first.surface && fourth.number == 4)
        surfaces.stop()
    }

    // A reader that missed the newest frame gets the display's frame again, though nothing changed.
    @Test func fillsTheSameFrameAgainWhenAsked() async throws {
        let surfaces = FrameSurfaces(display: display)
        let reader = surfaces.addReader()
        start(surfaces)
        let first = try #require(received.frames.first)
        surfaces.fillAgain()
        #expect(received.frames.map(\.number) == [1, 2])
        #expect(received.frames.last?.slot == 1)
        surfaces.release(first, reader: reader)
        surfaces.stop()
    }

    // A frame that finds every surface held says so, and fills once a reader goes.
    @Test func saysWhenEverySurfaceIsHeld() async throws {
        let surfaces = FrameSurfaces(display: display)
        let calls = Mutex(0)
        surfaces.everySurfaceHeld = { calls.withLock { $0 += 1 } }
        let reader = surfaces.addReader()
        start(surfaces)
        for count in 2...3 {
            draw()
            try await eventually(every: .milliseconds(5)) { received.frames.count == count }
        }
        #expect(calls.withLock { $0 } == 0)
        draw()
        try await eventually(every: .milliseconds(5)) { calls.withLock { $0 } >= 1 }
        #expect(received.frames.count == 3)
        surfaces.removeReader(reader)
        #expect(received.frames.count == 4, "a reader that went frees its surfaces")
        surfaces.stop()
    }

    @Test func stopsFillingWhenStopped() async throws {
        let surfaces = FrameSurfaces(display: display)
        start(surfaces)
        surfaces.stop()
        draw()
        try await Task.sleep(for: .milliseconds(50))
        #expect(received.frames.count == 1)
        start(surfaces)
        #expect(received.frames.count == 2, "the frame it shows now, again")
        surfaces.stop()
    }

    @Test func aNewSizeComesInNewSurfaces() async throws {
        let gpu = MachineDisplayTests.Scanout()
        let display = MachineDisplay(ramfb: nil)
        display.attach(gpu)
        gpu.enabled.withLock { $0 = true }
        gpu.shape.withLock { $0 = (640, 480) }
        display.gpuPresented(width: 640, height: 480, isDrawn: true)
        let surfaces = FrameSurfaces(display: display)
        start(surfaces)
        gpu.shape.withLock { $0 = (800, 600) }
        gpu.frames.withLock { $0 += 1 }
        display.gpuPresented(width: 800, height: 600, isDrawn: true)
        display.changed()
        try await eventually(every: .milliseconds(5)) { received.frames.count == 2 }
        let all = received.frames
        let old = try #require(all.first)
        let new = try #require(all.last)
        #expect(old.width == 640 && new.width == 800 && new.height == 600 && new.surface.height == 600)
        #expect(new.slot == 0 && new.surface !== old.surface)
        surfaces.stop()
    }

    // An accelerated GPU presents into a texture made on the surface, at the display's size, once the event says it
    // drew.
    @Test func presentsAnAcceleratedScanoutIntoTheSurface() async throws {
        let source = FakeScanoutSource()
        guard source.metalDevice != nil else { return }
        let display = MachineDisplay(ramfb: nil)
        let shown = AcceleratedDisplays(displays: [display], sources: [source])
        shown.take(
            .scanout(OSMatesGPU.GPUScanout(resource: 1, rectangle: GPURectangle(x: 0, y: 0, width: 320, height: 200))),
            on: 0)
        source.draw()
        shown.take(.flushed, on: 0)
        let surfaces = FrameSurfaces(display: display)
        start(surfaces)
        try await eventually(every: .milliseconds(5)) { received.frames.count == 1 }
        #expect(source.current.presents.map(\.width) == [320] && source.current.presents.map(\.height) == [200])
        #expect(source.current.presentedCursors == [false])
        #expect(received.frames.first?.surface.width == 320)

        shown.take(.cursor, on: 0)
        try await Task.sleep(for: .milliseconds(50))
        #expect(source.current.presents.count == 1, "a cursor's move draws nothing")

        source.draw()
        shown.take(.flushed, on: 0)
        try await eventually(every: .milliseconds(5)) { received.frames.count == 2 }
        #expect(received.frames.map(\.slot) == [0, 1])
        surfaces.stop()
    }

    // Frames stop while every app window is covered; a present the GPU ends after that leaves its surface free, so the
    // three surfaces still take three frames once frames go again.
    @Test func aPresentThatEndsAfterTheStopHoldsNoSurface() async throws {
        let source = FakeScanoutSource()
        guard source.metalDevice != nil else { return }
        let display = MachineDisplay(ramfb: nil)
        let shown = AcceleratedDisplays(displays: [display], sources: [source])
        shown.take(
            .scanout(OSMatesGPU.GPUScanout(resource: 1, rectangle: GPURectangle(x: 0, y: 0, width: 320, height: 200))),
            on: 0)
        shown.take(.flushed, on: 0)
        let surfaces = FrameSurfaces(display: display)
        _ = surfaces.addReader()
        start(surfaces)
        surfaces.stop()
        await source.settled()
        try await Task.sleep(for: .milliseconds(50))
        #expect(received.frames.isEmpty)
        start(surfaces)
        for count in 1...3 {
            if count > 1 {
                shown.take(.flushed, on: 0)
            }
            try await eventually(every: .milliseconds(5)) { received.frames.count == count }
        }
        #expect(Set(received.frames.map(\.slot)).count == 3, "each surface took a frame")
        surfaces.stop()
    }

    // A present the GPU never finishes holds its surface for a second at most.
    @Test func givesUpAPresentTheGPUNeverFinishes() async throws {
        let source = FakeScanoutSource()
        guard source.metalDevice != nil else { return }
        source.update { $0.holdsEvents = true }
        let display = MachineDisplay(ramfb: nil)
        let shown = AcceleratedDisplays(displays: [display], sources: [source])
        shown.take(
            .scanout(OSMatesGPU.GPUScanout(resource: 1, rectangle: GPURectangle(x: 0, y: 0, width: 320, height: 200))),
            on: 0)
        shown.take(.flushed, on: 0)
        let surfaces = FrameSurfaces(display: display)
        start(surfaces)
        #expect(source.current.presents.count == 1)
        source.update { $0.holdsEvents = false }
        shown.take(.flushed, on: 0)
        try await Task.sleep(for: .milliseconds(50))
        #expect(source.current.presents.count == 1, "the GPU still draws the first")
        try await Task.sleep(for: FrameSurfaces.staleAfter)
        shown.take(.flushed, on: 0)
        try await eventually(every: .milliseconds(5)) { received.frames.count == 1 }
        #expect(source.current.presents.count == 2)
        surfaces.stop()
    }
}
