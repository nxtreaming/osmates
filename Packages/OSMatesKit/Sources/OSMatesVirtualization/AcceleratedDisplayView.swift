import AppKit
import OSMatesGPU
import QuartzCore
import Virtualization

// The framework's view keeps the person's input; the GPU's display is drawn over it on a layer events pass through.
final class AcceleratedDisplayView: VZVirtualMachineView {
    let scanout: ScanoutView

    init(gpu: VirglGPU) {
        scanout = ScanoutView(gpu: gpu)
        super.init(frame: .zero)
        scanout.frame = bounds
        scanout.autoresizingMask = [.width, .height]
        addSubview(scanout)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    // Views the framework adds stay under the display.
    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        if subview !== scanout, scanout.superview === self {
            addSubview(scanout, positioned: .above, relativeTo: nil)
        }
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
        presenter.layer.zPosition = 1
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
