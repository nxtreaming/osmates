import AppKit
import OSMatesPresentation

// After a release this holds the focus and drops keys, without the beep of a view that takes none (ADR-0048).
final class DisplayContainerView: NSView {
    let displayView: NSView
    var displaySize: (width: Int, height: Int) {
        didSet { needsLayout = true }
    }
    var isCaptured = false {
        didSet {
            guard isCaptured != oldValue else { return }
            NSAccessibility.post(element: self, notification: .valueChanged)
        }
    }
    private let machineName: String

    init(displaying view: NSView, width: Int, height: Int, machineName: String) {
        displayView = view
        displaySize = (width, height)
        self.machineName = machineName
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        addSubview(view)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {}

    override func keyUp(with event: NSEvent) {}

    override func layout() {
        super.layout()
        displayView.frame = DisplayLayout.frame(
            width: displaySize.width, height: displaySize.height, in: bounds,
            backingScale: window?.backingScaleFactor ?? 2)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    // Whether a point of the window is on the display, not its bars.
    func showsDisplay(at windowPoint: NSPoint) -> Bool {
        displayView.frame.contains(convert(windowPoint, from: nil))
    }

    override func isAccessibilityElement() -> Bool { true }

    override func accessibilityRole() -> NSAccessibility.Role? { .group }

    override func accessibilityLabel() -> String? {
        String(localized: "Display of \(machineName)")
    }

    override func accessibilityValue() -> Any? {
        isCaptured ? String(localized: "Keyboard captured") : String(localized: "Keyboard released")
    }

    override func accessibilityHelp() -> String? {
        String(
            localized: "Click the display to send keys to the machine. Press Control-Option to release the keyboard.")
    }

    override func accessibilityIdentifier() -> String { "machine-display" }

    override func isAccessibilityFocused() -> Bool {
        window?.firstResponder === displayView || window?.firstResponder === self
    }
}
