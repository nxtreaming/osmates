import AppKit
import Foundation
import Metal
import OSMatesDomain
import OSMatesGPU
import OSMatesScanout
import OSMatesTesting
import QuartzCore
import Testing

@testable import OSMatesVirtualization

// The accelerated machine's view: the shared scanout over the view of the person's pointer, which takes the events.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct AcceleratedDisplayViewTests {
    func started(_ renderer: FakeGPURenderer) throws -> VirglGPU {
        let gpu = VirglGPU(width: 64, height: 48, edid: nil)
        try gpu.start { renderer }
        return gpu
    }

    // The display sits over the view of the person's pointer, its sibling, at its window's pixels; the pointer's view
    // takes the events and the focus (ADR-0175).
    @Test func theDisplaySitsOverThePointersViewAtItsPixels() throws {
        let gpu = try started(FakeGPURenderer())
        defer { gpu.stop() }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 400), styleMask: [.titled], backing: .buffered,
            defer: false)
        let machineView = AcceleratedInputView(shown: DisplaySpec(width: 1280, height: 800)) { _ in }
        let view = AcceleratedDisplayView(machineView, source: gpu)
        defer { view.stop() }
        #expect(view.subviews == [machineView, view.scanout], "siblings, the display on top")
        view.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
        window.contentView?.addSubview(view)
        let layer = view.scanout.metalLayer
        let scale = window.backingScaleFactor
        #expect(layer.drawableSize == ScanoutLayout.drawableSize(of: CGSize(width: 640, height: 400), scale: scale))
        #expect(layer.contentsScale == scale)
        view.setFrameSize(NSSize(width: 800, height: 500))
        #expect(view.scanout.frame == view.bounds && machineView.frame == view.bounds)
        #expect(layer.drawableSize == ScanoutLayout.drawableSize(of: CGSize(width: 800, height: 500), scale: scale))
        #expect(layer.device === gpu.metalDevice && layer.pixelFormat == .bgra8Unorm && !layer.framebufferOnly)

        #expect(view.scanout.hitTest(NSPoint(x: 100, y: 100)) == nil)
        let hit = try #require(view.hitTest(NSPoint(x: 100, y: 100)))
        #expect(hit === machineView, "the pointer's view takes the event")
        #expect(window.makeFirstResponder(machineView) && window.firstResponder === machineView)
    }
}
