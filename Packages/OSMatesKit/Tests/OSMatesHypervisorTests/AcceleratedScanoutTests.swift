import CoreGraphics
import Foundation
import OSMatesDomain
import OSMatesGPU
import OSMatesScanout
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesHypervisor

// An accelerated GPU's scanout on the engine's display: the ramfb until the guest's driver sets the scanout up, the
// scanout through Metal once it does, the ramfb again when the GPU stops showing it, and screenshots, waits and videos
// in the guest's pixels, read from the renderer (ADR-0157, ADR-0030 point 4, ADR-0114 points 9 and 10).
@Suite(.timeLimit(.minutes(1))) struct AcceleratedScanoutTests {
    let memory: GuestMemory
    let ramfb: Ramfb
    let display: MachineDisplay
    let source = FakeScanoutSource()
    let shown: AcceleratedDisplays
    let clock = MachineDisplayTests.Clock()
    let sizes = MachineDisplayTests.Sizes()

    init() {
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 4096)
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: 1 << 20)
        memory = GuestMemory(base: 0x4000_0000, size: 1 << 20, pointer: pointer)
        ramfb = Ramfb(memory: memory)
        let clock = clock
        display = MachineDisplay(ramfb: ramfb, scale: 2, epoch: DisplayEpoch(rawValue: 0x20)) {
            clock.time.withLock { $0 }
        }
        let sizes = sizes
        shown = AcceleratedDisplays(displays: [display], sources: [source]) { width, height in
            sizes.reported.withLock { $0.append("\(width)x\(height)") }
        }
    }

    // The firmware sets a mode of 64 by 32 on the ramfb.
    func setRamfbMode() {
        var configuration = Data()
        for field: UInt32 in [0, 0x4000_1000, 0x3432_5258, 0, 64, 32, 256] {
            configuration.append(contentsOf: field.bigEndianBytes)
        }
        ramfb.configure(configuration)
    }

    func scanout(_ resource: UInt32, _ width: UInt32, _ height: UInt32) -> GPUDisplayChange {
        .scanout(
            OSMatesGPU.GPUScanout(
                resource: resource, rectangle: GPURectangle(x: 0, y: 0, width: width, height: height)))
    }

    // The guest's driver sets a scanout of `width` by `height` up and draws on it.
    func draw(_ resource: UInt32 = 1, _ width: UInt32 = 2880, _ height: UInt32 = 1800) {
        shown.take(scanout(resource, width, height), on: 0)
        source.draw()
        shown.take(.flushed, on: 0)
    }

    func isLive(_ source: MachineDisplay.WindowSource) -> Bool? {
        guard case .scanout(let shown, let isLive) = source else { return nil }
        #expect(shown === self.source)
        return isLive
    }

    // MARK: - The source switch

    @Test func theRamfbShowsUntilTheGuestsDriverTakesOver() {
        setRamfbMode()
        #expect(display.shownFramebuffer?.isGPU == false && display.size?.width == 64)
        #expect(isLive(display.windowSource) == nil, "the ramfb is an image")
        shown.take(.cursor, on: 0)
        #expect(display.shownFramebuffer?.isGPU == false, "a cursor sets nothing up")

        shown.take(scanout(1, 2880, 1800), on: 0)
        #expect(display.shownFramebuffer?.isGPU == true && display.size?.width == 2880)
        #expect(isLive(display.windowSource) == true)
        #expect(sizes.reported.withLock { $0 } == ["2880x1800"], "the first size the driver set up")
        shown.take(.flushed, on: 0)
        #expect(display.current(fallback: (1920, 1200)).isGPU && display.checkSource() == .gpu)
    }

    // A stop or a reset of the renderer leaves no scanout; the last frame stays a second, then the ramfb shows.
    @Test func aGPUThatStopsShowingGoesBackToTheRamfb() {
        setRamfbMode()
        draw()
        #expect(display.checkSource() == .gpu)
        shown.take(.scanout(nil), on: 0)
        #expect(display.shownFramebuffer?.isGPU == true && isLive(display.windowSource) == false, "the last frame")
        #expect(display.checkSource() == nil)
        clock.advance(by: MachineDisplay.quietInterval)
        #expect(display.shownFramebuffer?.isGPU == false && display.size?.width == 64)
        #expect(isLive(display.windowSource) == nil)
        clock.advance(by: MachineDisplay.fallbackDelay - MachineDisplay.quietInterval)
        #expect(display.checkSource() == .firmware, "as Windows' basic display is reported")
    }

    // ADR-0114's rule: the ramfb's pixels change while the GPU has been quiet for a second, as when the guest's driver
    // gave the firmware's framebuffer back.
    @Test func theRamfbChangingWhileTheGPUIsQuietShowsIt() {
        setRamfbMode()
        draw()
        _ = display.shownFramebuffer
        clock.advance(by: .seconds(2))
        memory.write(Data(repeating: 0x55, count: 4096), at: 0x4000_1000)
        _ = display.shownFramebuffer
        clock.advance(by: MachineDisplay.sampleInterval)
        #expect(display.shownFramebuffer?.isGPU == false)
        #expect(isLive(display.windowSource) == nil)
        draw()
        #expect(display.shownFramebuffer?.isGPU == true, "drawn again")
    }

    // A GPU whose renderer never ran sets nothing up, so the display keeps the ramfb, its screenshots too.
    @Test func aGPUWhoseRendererDidNotStartLeavesTheRamfb() async throws {
        let gpu = VirglGPU(width: 64, height: 48, edid: nil)
        struct Refused: Error {}
        #expect(throws: GPUStartError.self) { try gpu.start { throw Refused() } }
        let display = MachineDisplay(ramfb: ramfb)
        _ = AcceleratedDisplays(displays: [display], sources: [gpu.scanout(0)])
        setRamfbMode()
        let capture = try #require(await display.capture())
        #expect(capture.width == 64 && capture.height == 32 && display.shownFramebuffer?.isGPU == false)
        #expect(await display.readImage()?.width == 64)
    }

    // MARK: - Guest pixels

    // A screenshot reads the scanout at its own size, whatever the window's, and waits see each of its frames.
    @Test func screenshotsAndWaitsAreInTheGuestsPixels() async throws {
        setRamfbMode()
        draw(1, 1280, 800)
        let capture = try #require(await display.capture())
        #expect(capture.width == 1280 && capture.height == 800)
        #expect(source.current.reads.map(\.width) == [1280] && source.current.reads.map(\.height) == [800])
        let thumbnail = try #require(await display.readPNG(maxPixelSize: 320))
        #expect(thumbnail.width == 320 && thumbnail.height == 200)
        #expect(await display.readImage()?.width == 1280)

        let before = display.frame
        let waiting = Task { [display] in
            try await display.wait(for: .changed(since: before), timeout: .seconds(10), fallback: (1920, 1200))
        }
        source.draw()
        shown.take(.flushed, on: 0)
        let (state, isSatisfied) = try await waiting.value
        #expect(isSatisfied && state.width == 1280 && state.isGPU)
        #expect(display.frame.changed(since: before) && display.frame.epoch == before.epoch)
    }

    // The worker's Dock tile takes a 256-pixel thumbnail each second while the guest draws: the renderer draws the 5K
    // scanout at twice that before reading it, where reading it whole held its thread up to 97 ms, which the guest's
    // drawing waited behind. Screenshots and the last frame stay whole.
    @Test func aThumbnailReadsTheScanoutAtTwiceItsSize() async throws {
        setRamfbMode()
        draw(1, 5120, 2724)
        let tile = try #require(await display.readPNG(maxPixelSize: 256))
        #expect(tile.width == 256 && tile.height == 136)
        #expect(source.current.reads.map(\.width) == [512] && source.current.reads.map(\.height) == [272])
        let capture = try #require(await display.capture())
        #expect(capture.width == 5120 && capture.height == 2724 && source.current.reads.last?.width == 5120)

        draw(2, 320, 200)
        _ = try #require(await display.readPNG(maxPixelSize: 256))
        #expect(source.current.reads.last?.width == 320, "a scanout within twice the size is read as it is")
    }

    // A read the renderer fails is no screenshot, rather than another frame's.
    @Test func aFailedReadIsNoScreenshot() async {
        setRamfbMode()
        draw()
        source.update { $0.failsReads = true }
        #expect(await display.capture() == nil)
    }

    // The guest sizes its scanout: one past the engine's largest display, a side past 8184 or more than 16,777,216
    // pixels, is not read into the worker.
    @Test func aScanoutPastTheLargestDisplayIsNotRead() async {
        setRamfbMode()
        draw(1, 8192, 2048)
        #expect(await display.capture() == nil)
        #expect(await display.readImage()?.width != 8192 && source.current.reads.isEmpty)
        draw(2, 4104, 4096)
        #expect(await display.capture() == nil)
        #expect(source.current.reads.isEmpty)
    }

    // Windows' 5K display of ADR-0206 on the accelerated GPU is read whole.
    @Test func aWindows5KScanoutIsRead() async throws {
        setRamfbMode()
        draw(1, 5120, 2880)
        let captured = try #require(await display.capture())
        #expect(captured.width == 5120 && captured.height == 2880)
        #expect(sizes.reported.withLock { $0 } == ["5120x2880"])
    }

    // A new mode keeps the last frame until the guest draws on the new scanout, and the window keeps the layer's.
    @Test func aModeChangeKeepsTheLastFrameUntilTheGuestDraws() {
        setRamfbMode()
        draw(1, 2880, 1800)
        shown.take(scanout(2, 1440, 900), on: 0)
        let resizing = display.current(fallback: (1920, 1200))
        #expect(resizing.isResizing && resizing.width == 2880)
        #expect(isLive(display.windowSource) == false)
        shown.take(.flushed, on: 0)
        let drawn = display.current(fallback: (1920, 1200))
        #expect(!drawn.isResizing && drawn.width == 1440 && isLive(display.windowSource) == true)
        #expect(sizes.reported.withLock { $0 } == ["2880x1800", "1440x900"])
    }

    // MARK: - Displays

    // Only the first display's sizes are the machine's; another follows its own window (ADR-0188).
    @Test func eachDisplayShowsItsOwnScanout() {
        let other = MachineDisplay(ramfb: nil, scale: 2)
        let second = FakeScanoutSource()
        let sizes = MachineDisplayTests.Sizes()
        let shown = AcceleratedDisplays(displays: [display, other], sources: [source, second]) { width, height in
            sizes.reported.withLock { $0.append("\(width)x\(height)") }
        }
        let watched = MachineDisplayTests.Sizes()
        other.watchSize { width, height in watched.reported.withLock { $0.append("\(width)x\(height)") } }
        #expect(other.shownFramebuffer == nil, "nothing before the guest sets it up")
        shown.take(scanout(3, 1280, 800), on: 1)
        shown.take(.flushed, on: 1)
        #expect(other.shownFramebuffer?.width == 1280 && display.shownFramebuffer == nil)
        #expect(sizes.reported.withLock { $0 }.isEmpty && watched.reported.withLock { $0 } == ["1280x800"])
        guard case .scanout(let presented, true) = other.windowSource else {
            Issue.record("the second display presents its own scanout")
            return
        }
        #expect(presented === second)
        shown.take(.flushed, on: 4)
        #expect(shown.scanouts.count == 2, "a scanout past the displays changes nothing")
    }

    // A display the GPU has no source for keeps what it had.
    @Test func aDisplayWithoutASourceKeepsItsOwn() {
        let other = MachineDisplay(ramfb: nil)
        let shown = AcceleratedDisplays(displays: [display, other], sources: [source])
        #expect(shown.scanouts.count == 1)
        shown.take(scanout(1, 1280, 800), on: 1)
        #expect(other.shownFramebuffer == nil)
    }

    // MARK: - On the renderer

    // The device's changes on the renderer's thread reach the display, and its reads come from the renderer.
    @Test func theRenderersChangesReachTheDisplay() async throws {
        let renderer = FakeGPURenderer()
        let gpu = VirglGPU(width: 64, height: 48, edid: nil)
        try gpu.start { renderer }
        defer { gpu.stop() }
        let display = MachineDisplay(ramfb: ramfb)
        let shown = AcceleratedDisplays(displays: [display], sources: [gpu.scanout(0)])
        gpu.onDisplayChange { scanout, change in shown.take(change, on: scanout) }
        setRamfbMode()
        let words = { (values: [UInt32]) in values.flatMap { withUnsafeBytes(of: $0.littleEndian, Array.init) } }
        let requests: [[UInt32]] = [
            [0x0101, 0, 0, 0, 0, 0, 1, 2, 64, 48], [0x0103, 0, 0, 0, 0, 0, 0, 0, 64, 48, 0, 1],
        ]
        for request in requests {
            let bytes = try GPURequest(Data(words(request)))
            await withCheckedContinuation { continuation in
                gpu.execute(bytes, on: .control) { _ in continuation.resume() }
            }
        }
        #expect(display.shownFramebuffer?.isGPU == true && display.size?.width == 64)
        let flush = try GPURequest(Data(words([0x0104, 0, 0, 0, 0, 0, 0, 0, 64, 48, 1, 0])))
        await withCheckedContinuation { continuation in
            gpu.execute(flush, on: .control) { _ in continuation.resume() }
        }
        #expect(display.checkSource() == .gpu)
        let capture = try #require(await display.capture())
        #expect(capture.width == 64 && capture.height == 48)
        let read = try #require(renderer.current.reads.last)
        #expect(read.frame.scanout?.resource == 1 && read.width == 64 && read.height == 48)
    }
}
