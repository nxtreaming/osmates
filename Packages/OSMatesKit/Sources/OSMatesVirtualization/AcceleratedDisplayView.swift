import AppKit
import OSMatesGPU
import QuartzCore
import Virtualization

// The framework's view, which takes the person's input, and over it the GPU's display, a sibling events pass through.
final class AcceleratedDisplayView: NSView {
    let machineView: VZVirtualMachineView
    let scanout: ScanoutView

    init(_ machineView: VZVirtualMachineView, gpu: VirglGPU) {
        self.machineView = machineView
        scanout = ScanoutView(gpu: gpu)
        super.init(frame: .zero)
        for view in [machineView, scanout] {
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
            addSubview(view)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    func stop() {
        scanout.stop()
    }
}

// The Metal layer the display is drawn on, at the window's pixels, refreshed with the screen it is on.
final class ScanoutView: NSView {
    let presenter: ScanoutPresenter
    private var link: CADisplayLink?

    init(gpu: VirglGPU) {
        presenter = ScanoutPresenter(gpu: gpu)
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        presenter.isVisible = { [weak self] in
            self?.window.map { $0.occlusionState.contains(.visible) && !$0.isMiniaturized } ?? false
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func makeBackingLayer() -> CALayer {
        presenter.layer
    }

    override var isOpaque: Bool { true }

    // The person's input goes to the framework's view beneath.
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        sizeDrawable()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        sizeDrawable()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        link?.invalidate()
        link = nil
        sizeDrawable()
        guard window != nil else { return }
        let link = displayLink(target: presenter, selector: #selector(ScanoutPresenter.step(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func sizeDrawable() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        presenter.layer.contentsScale = scale
        presenter.layer.drawableSize = ScanoutLayout.drawableSize(of: bounds.size, scale: scale)
    }

    func stop() {
        link?.invalidate()
        link = nil
    }
}
