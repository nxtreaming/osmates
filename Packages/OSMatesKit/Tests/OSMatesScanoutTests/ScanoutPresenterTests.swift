import AppKit
import Foundation
import Metal
import OSMatesExpectations
import OSMatesGPU
import OSMatesTesting
import QuartzCore
import Testing

@testable import OSMatesScanout

// One present for each new frame or drawable size, at a tick and one at a time, at the layer's pixels.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct ScanoutPresenterTests {
    typealias Shown = PresentPacer.Shown

    static func words(_ values: UInt32...) -> [UInt8] {
        values.flatMap { withUnsafeBytes(of: $0.littleEndian, Array.init) }
    }

    static func header(_ type: UInt32) -> [UInt8] {
        words(type, 0, 0, 0, 0, 0)
    }

    func started(_ renderer: FakeGPURenderer) throws -> VirglGPU {
        let gpu = VirglGPU(width: 64, height: 48, edid: nil)
        try gpu.start { renderer }
        return gpu
    }

    func send(_ gpu: VirglGPU, _ bytes: [UInt8], on queue: GPUQueue = .control) async throws {
        let request = try GPURequest(Data(bytes))
        await withCheckedContinuation { continuation in
            gpu.execute(request, on: queue) { _ in continuation.resume() }
        }
    }

    // A 64 by 48 resource on the scanout.
    func show(_ gpu: VirglGPU) async throws {
        try await send(gpu, Self.header(0x0101) + Self.words(1, 2, 64, 48))
        try await send(gpu, Self.header(0x0103) + Self.words(0, 0, 64, 48, 0, 1))
    }

    func flush(_ gpu: VirglGPU) async throws {
        try await send(gpu, Self.header(0x0104) + Self.words(0, 0, 64, 48, 1, 0))
    }

    // Once the GPU's thread has done what was asked of it before, presents included.
    func settled(_ gpu: VirglGPU) async {
        await withCheckedContinuation { continuation in gpu.afterQueuedWork { continuation.resume() } }
    }

    // MARK: - Pacing

    @Test func presentsEachChangeOnceAndOneAtATime() {
        var pacer = PresentPacer()
        let start = ContinuousClock.now
        let first = Shown(generation: 0, width: 2560, height: 1600)
        let flushed = Shown(generation: 1, width: 2560, height: 1600)
        #expect(pacer.next(first, at: start) == 1)
        #expect(pacer.next(flushed, at: start) == nil, "one in flight")
        pacer.finished(1)
        #expect(pacer.next(first, at: start) == nil, "nothing new")
        #expect(pacer.next(flushed, at: start) == 2)
        pacer.finished(2)
        #expect(pacer.next(Shown(generation: 1, width: 2880, height: 1800), at: start) == 3, "another drawable size")
    }

    @Test func aPresentTheGPUDoesNotFinishHoldsTheNextOneSecond() {
        var pacer = PresentPacer()
        let start = ContinuousClock.now
        #expect(pacer.next(Shown(generation: 0, width: 64, height: 48), at: start) == 1)
        let next = Shown(generation: 1, width: 64, height: 48)
        #expect(pacer.next(next, at: start + .milliseconds(999)) == nil)
        #expect(pacer.next(next, at: start + PresentPacer.staleAfter) == 2)
        pacer.finished(1)
        #expect(pacer.inFlight?.number == 2, "a late finish does not end the newer present")
    }

    @Test func aMissedDrawableIsDueAtTheNextRefresh() {
        var pacer = PresentPacer()
        let start = ContinuousClock.now
        let shown = Shown(generation: 4, width: 64, height: 48)
        #expect(pacer.next(shown, at: start) == 1)
        pacer.missed(1)
        #expect(pacer.inFlight == nil && pacer.shown == nil)
        #expect(pacer.next(shown, at: start) == 2)
    }

    // MARK: - On the GPU's renderer

    // A refresh draws the display when it shows something new or the drawable changed size, and only then.
    @Test func drawsWhatIsNewAtARefresh() async throws {
        let renderer = FakeGPURenderer()
        let gpu = try started(renderer)
        defer { gpu.stop() }
        let layer = CAMetalLayer.scanout(on: gpu.metalDevice)
        let presenter = ScanoutPresenter(source: gpu, layer: layer)
        layer.drawableSize = CGSize(width: 128, height: 96)
        presenter.tick()
        try await eventually(every: .milliseconds(5)) { presenter.presented == 1 }
        #expect(renderer.current.presents.map(\.frame) == [GPUFrame()], "black without a scanout")
        presenter.tick()
        presenter.tick()
        await settled(gpu)
        #expect(renderer.current.presents.count == 1)

        try await show(gpu)
        presenter.tick()
        try await eventually(every: .milliseconds(5)) { presenter.presented == 2 }
        let shown = try #require(renderer.current.presents.last)
        #expect(shown.frame.scanout?.resource == 1 && shown.width == 128 && shown.height == 96)
        try await flush(gpu)
        presenter.tick()
        try await eventually(every: .milliseconds(5)) { presenter.presented == 3 }

        layer.drawableSize = CGSize(width: 256, height: 192)
        presenter.tick()
        try await eventually(every: .milliseconds(5)) { presenter.presented == 4 }
        let resized = try #require(renderer.current.presents.last)
        #expect(resized.width == 256 && resized.height == 192)

        presenter.isVisible = { false }
        try await flush(gpu)
        presenter.tick()
        await settled(gpu)
        #expect(renderer.current.presents.count == 4, "a window off screen draws nothing")
        presenter.isVisible = { true }
        presenter.tick()
        try await eventually(every: .milliseconds(5)) { presenter.presented == 5 }
    }

    // An unsignalled present holds the next a second at most; a failed one waits for the display to change.
    @Test func aStuckOrFailedPresentHoldsNoLonger() async throws {
        let renderer = FakeGPURenderer()
        renderer.update { $0.holdsEvents = true }
        let gpu = try started(renderer)
        defer { gpu.stop() }
        let layer = CAMetalLayer.scanout(on: gpu.metalDevice)
        let presenter = ScanoutPresenter(source: gpu, layer: layer)
        layer.drawableSize = CGSize(width: 64, height: 48)
        let start = ContinuousClock.now
        presenter.tick(at: start)
        await settled(gpu)
        #expect(renderer.current.presents.count == 1 && presenter.presented == 0)
        try await show(gpu)
        presenter.tick(at: start + .milliseconds(500))
        await settled(gpu)
        #expect(renderer.current.presents.count == 1, "one at a time")
        renderer.update { $0.holdsEvents = false }
        presenter.tick(at: start + PresentPacer.staleAfter)
        // The event's value passes both presents.
        try await eventually(every: .milliseconds(5)) { presenter.presented == 2 }
        #expect(renderer.current.presents.count == 2)

        renderer.update { $0.failing = [.present] }
        try await flush(gpu)
        presenter.tick()
        try await eventually(every: .milliseconds(5)) { presenter.pacer.inFlight == nil }
        #expect(gpu.counters.rendererErrors == 1)
        presenter.tick()
        await settled(gpu)
        #expect(gpu.counters.rendererErrors == 1, "not again until something changes")
        renderer.update { $0.failing = [] }
        try await flush(gpu)
        presenter.tick()
        try await eventually(every: .milliseconds(5)) { presenter.presented == 3 }
    }

    // MARK: - The frame's hand-off

    // Each new frame goes to a drawable of the layer's size, which shows once the GPU signals that it drew into it;
    // while one is on its way, the presenter says it has work, so an owner whose refreshes pause keeps them going.
    @Test func handsEachFrameToADrawableThatShowsOnceTheGPUDrew() async throws {
        let source = FakeScanoutSource()
        let layer = FakeScanoutLayer(device: source.metalDevice)
        layer.drawableSize = CGSize(width: 2880, height: 1800)
        let presenter = ScanoutPresenter(source: source, layer: layer)
        #expect(presenter.isPresenting, "the first frame is due")
        presenter.tick()
        #expect(layer.drawables.count == 1)
        try await eventually(every: .milliseconds(5)) { presenter.presented == 1 }
        let first = try #require(layer.drawables.first)
        #expect(first.presentCount == 1 && source.current.presents.map(\.width) == [2880])
        #expect(source.current.presents.map(\.height) == [1800])
        #expect(!presenter.isPresenting)

        presenter.tick()
        #expect(layer.drawables.count == 1, "nothing new")
        source.draw()
        #expect(presenter.isPresenting)
        presenter.tick()
        try await eventually(every: .milliseconds(5)) { presenter.presented == 2 }
        #expect(layer.drawables.map(\.presentCount) == [1, 1], "each drawable shows once")
    }

    @Test func aDrawableTheGPUHasNotDrawnIntoDoesNotShow() async throws {
        let source = FakeScanoutSource()
        source.update { $0.holdsEvents = true }
        let layer = FakeScanoutLayer(device: source.metalDevice)
        layer.drawableSize = CGSize(width: 64, height: 48)
        let presenter = ScanoutPresenter(source: source, layer: layer)
        let start = ContinuousClock.now
        presenter.tick(at: start)
        await source.settled()
        #expect(layer.drawables.map(\.presentCount) == [0] && presenter.isPresenting, "on its way")
        source.draw()
        presenter.tick(at: start + .milliseconds(999))
        #expect(layer.drawables.count == 1, "one at a time")
        source.update { $0.holdsEvents = false }
        presenter.tick(at: start + PresentPacer.staleAfter)
        try await eventually(every: .milliseconds(5)) { presenter.presented == 2 }
        #expect(layer.drawables.map(\.presentCount) == [1, 1], "the event's value passes both")
    }

    // A present the GPU failed leaves its drawable unshown and waits for a change; no drawable is the same frame due.
    @Test func aFailedPresentOrAMissingDrawableShowsNothing() async throws {
        let source = FakeScanoutSource()
        source.update { $0.failsPresents = true }
        let layer = FakeScanoutLayer(device: source.metalDevice)
        layer.drawableSize = CGSize(width: 64, height: 48)
        let presenter = ScanoutPresenter(source: source, layer: layer)
        presenter.tick()
        try await eventually(every: .milliseconds(5)) { presenter.pacer.inFlight == nil }
        #expect(layer.drawables.map(\.presentCount) == [0] && presenter.presented == 0)
        #expect(!presenter.isPresenting, "not again until something changes")
        presenter.tick()
        #expect(layer.drawables.count == 1)

        source.update { $0.failsPresents = false }
        layer.withholdsDrawables = true
        source.draw()
        presenter.tick()
        #expect(layer.drawables.count == 1 && presenter.isPresenting, "no drawable came")
        layer.withholdsDrawables = false
        presenter.tick()
        try await eventually(every: .milliseconds(5)) { presenter.presented == 1 }
        #expect(layer.drawables.map(\.presentCount) == [0, 1])
    }

    @Test func aHiddenWindowOrAnEmptyLayerDrawsNothing() async throws {
        let source = FakeScanoutSource()
        let layer = FakeScanoutLayer(device: source.metalDevice)
        let presenter = ScanoutPresenter(source: source, layer: layer)
        presenter.tick()
        #expect(layer.drawables.isEmpty && !presenter.isPresenting, "no pixels yet")
        layer.drawableSize = CGSize(width: 64, height: 48)
        presenter.isVisible = { false }
        presenter.tick()
        #expect(layer.drawables.isEmpty && !presenter.isPresenting)
        presenter.isVisible = { true }
        presenter.tick()
        try await eventually(every: .milliseconds(5)) { presenter.presented == 1 }
        layer.drawableSize = CGSize(width: 128, height: 96)
        #expect(presenter.isPresenting, "another size")
        presenter.tick()
        try await eventually(every: .milliseconds(5)) { presenter.presented == 2 }
        #expect(source.current.presents.map(\.width) == [64, 128])
    }

    @Test func withoutAMetalDeviceNothingIsPresented() {
        let source = FakeScanoutSource(metalDevice: nil)
        let layer = FakeScanoutLayer(device: MTLCreateSystemDefaultDevice())
        layer.drawableSize = CGSize(width: 64, height: 48)
        let presenter = ScanoutPresenter(source: source, layer: layer)
        presenter.tick()
        #expect(layer.drawables.isEmpty && !presenter.isPresenting)
    }

    // MARK: - Scale

    @Test func drawsAtTheWindowsPixels() {
        let size = CGSize(width: 1280, height: 800)
        #expect(ScanoutLayout.drawableSize(of: size, scale: 2) == CGSize(width: 2560, height: 1600))
        #expect(ScanoutLayout.drawableSize(of: size, scale: 1) == size)
        #expect(
            ScanoutLayout.drawableSize(of: CGSize(width: 1001, height: 601), scale: 1.5)
                == CGSize(width: 1502, height: 902))
        #expect(ScanoutLayout.drawableSize(of: .zero, scale: 2) == CGSize(width: 1, height: 1))
        #expect(ScanoutLayout.drawableSize(of: size, scale: 0) == size, "a window without a screen")
    }

    // The view's layer is the Metal layer, at its window's pixels, and lets every event through.
    @Test func theViewDrawsAtItsWindowsPixelsAndTakesNoEvents() throws {
        let source = FakeScanoutSource()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 400), styleMask: [.titled], backing: .buffered,
            defer: false)
        let view = ScanoutView(source: source, refreshesItself: false)
        defer { view.stop() }
        view.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
        window.contentView?.addSubview(view)
        let layer = view.metalLayer
        let scale = window.backingScaleFactor
        #expect(layer.drawableSize == ScanoutLayout.drawableSize(of: CGSize(width: 640, height: 400), scale: scale))
        #expect(layer.contentsScale == scale && view.layer === layer)
        view.setFrameSize(NSSize(width: 800, height: 500))
        #expect(layer.drawableSize == ScanoutLayout.drawableSize(of: CGSize(width: 800, height: 500), scale: scale))
        #expect(layer.device === source.metalDevice && layer.pixelFormat == .bgra8Unorm && !layer.framebufferOnly)
        #expect(layer.isOpaque && view.hitTest(NSPoint(x: 100, y: 100)) == nil)
        #expect(view.presenter.layer === layer)
    }
}
