import AppKit
import QuartzCore

// The Metal layer a scanout is drawn on, at the window's pixels. One that refreshes itself presents at each refresh of
// the screen it is on; any other's owner ticks the presenter at its own pace. Events pass through it to the view
// beneath, which takes the person's pointer.
@MainActor
public final class ScanoutView: NSView {
    public let presenter: ScanoutPresenter
    public let metalLayer: CAMetalLayer
    private let refreshesItself: Bool
    private var link: CADisplayLink?

    public init(source: any ScanoutSource, refreshesItself: Bool = true) {
        metalLayer = CAMetalLayer.scanout(on: source.metalDevice)
        presenter = ScanoutPresenter(source: source, layer: metalLayer)
        self.refreshesItself = refreshesItself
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

    public override func makeBackingLayer() -> CALayer {
        metalLayer
    }

    public override var isOpaque: Bool { true }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        sizeDrawable()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        sizeDrawable()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        link?.invalidate()
        link = nil
        sizeDrawable()
        guard refreshesItself, window != nil else { return }
        let link = displayLink(target: presenter, selector: #selector(ScanoutPresenter.step(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func sizeDrawable() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = ScanoutLayout.drawableSize(of: bounds.size, scale: scale)
    }

    public func stop() {
        link?.invalidate()
        link = nil
    }
}
