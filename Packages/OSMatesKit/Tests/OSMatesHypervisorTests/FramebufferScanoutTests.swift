import AppKit
import CoreGraphics
import Foundation
import OSMatesDomain
import OSMatesGPU
import OSMatesScanout
import OSMatesTesting
import Testing

@testable import OSMatesHypervisor

// The engine's window draws the ramfb as an image and an accelerated GPU's scanout on the shared Metal layer, over the
// frame the image would have, at the window's pixels; the person's pointer still goes to the window's view.
@MainActor @Suite(.timeLimit(.minutes(1))) struct FramebufferScanoutTests {
    let memory: GuestMemory
    let ramfb: Ramfb
    let display: MachineDisplay
    let source = FakeScanoutSource()
    let shown: AcceleratedDisplays
    let clock = MachineDisplayTests.Clock()
    let view: FramebufferView
    let window: NSWindow

    init() {
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 4096)
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: 1 << 20)
        memory = GuestMemory(base: 0x4000_0000, size: 1 << 20, pointer: pointer)
        ramfb = Ramfb(memory: memory)
        let clock = clock
        display = MachineDisplay(ramfb: ramfb, scale: 2) { clock.time.withLock { $0 } }
        shown = AcceleratedDisplays(displays: [display], sources: [source])
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 400), styleMask: [.titled], backing: .buffered,
            defer: false)
        view = FramebufferView(display: display, input: { _ in })
        view.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
        window.contentView?.addSubview(view)
    }

    func setRamfbMode() {
        var configuration = Data()
        for field: UInt32 in [0, 0x4000_1000, 0x3432_5258, 0, 64, 32, 256] {
            configuration.append(contentsOf: field.bigEndianBytes)
        }
        ramfb.configure(configuration)
    }

    func draw(_ width: UInt32 = 1280, _ height: UInt32 = 800) {
        shown.take(
            .scanout(
                OSMatesGPU.GPUScanout(resource: 1, rectangle: GPURectangle(x: 0, y: 0, width: width, height: height))),
            on: 0)
        source.draw()
        shown.take(.flushed, on: 0)
    }

    func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(condition())
    }

    @Test func theRamfbIsAnImageAndTheScanoutIsPresented() async throws {
        setRamfbMode()
        view.refresh()
        #expect(view.layer?.contents != nil && view.scanout == nil, "the firmware's framebuffer")

        draw()
        view.refresh()
        let scanout = try #require(view.scanout?.view)
        #expect(!scanout.isHidden && scanout.superview === view && view.layer?.contents == nil)
        #expect(scanout.frame == view.bounds, "the window's shape")
        let scale = window.backingScaleFactor
        let pixels = ScanoutLayout.drawableSize(of: CGSize(width: 640, height: 400), scale: scale)
        #expect(scanout.metalLayer.drawableSize == pixels, "one guest pixel per screen pixel at scale 2 on Retina")
        // An off-screen test window is never visible, which the presenter would wait for.
        scanout.presenter.isVisible = { true }
        view.refresh()
        try await eventually { scanout.presenter.presented == 1 }
        let present = try #require(source.current.presents.first)
        #expect(present.width == Int(640 * scale) && present.height == Int(400 * scale))
        #expect(view.hitTest(NSPoint(x: 100, y: 100)) === view, "the pointer goes to the window's view")

        source.draw()
        shown.take(.flushed, on: 0)
        view.refresh()
        try await eventually { scanout.presenter.presented == 2 }
        view.refresh()
        #expect(source.current.presents.count == 2, "only what is new")
    }

    // A window of another shape shows the scanout letterboxed, where the image would be.
    @Test func theScanoutIsLetterboxedAsTheImageWouldBe() throws {
        setRamfbMode()
        draw(1280, 800)
        view.setFrameSize(NSSize(width: 800, height: 400))
        view.refresh()
        let scanout = try #require(view.scanout?.view)
        #expect(scanout.frame == NSRect(x: 80, y: 0, width: 640, height: 400))
        #expect(scanout.frame == FramebufferView.frame(of: 1280, 800, in: view.bounds))
        draw(1280, 1024)
        view.refresh()
        #expect(scanout.frame == FramebufferView.frame(of: 1280, 1024, in: view.bounds))
    }

    // Once the GPU no longer shows, the layer goes and the ramfb is drawn again.
    @Test func theRamfbAgainHidesTheScanout() throws {
        setRamfbMode()
        draw()
        view.refresh()
        let scanout = try #require(view.scanout?.view)
        shown.take(.scanout(nil), on: 0)
        view.refresh()
        #expect(!scanout.isHidden, "the last frame stays while the driver replaces the scanout")
        clock.advance(by: MachineDisplay.quietInterval)
        view.refresh()
        #expect(scanout.isHidden && view.layer?.contents != nil)
        draw()
        view.refresh()
        #expect(!scanout.isHidden && view.scanout?.view === scanout, "the same layer for the same GPU")
    }

    // The 2D GPU's scanout stays an image, as before.
    @Test func aFramebufferTheHostHasIsAnImage() {
        let gpu = MachineDisplayTests.Scanout()
        let display = MachineDisplay(ramfb: nil)
        display.attach(gpu)
        let view = FramebufferView(display: display, input: { _ in })
        view.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
        window.contentView?.addSubview(view)
        gpu.enabled.withLock { $0 = true }
        display.gpuPresented(width: 1920, height: 1200, isDrawn: true)
        view.refresh()
        #expect(view.scanout == nil && view.layer?.contents != nil)
    }
}
