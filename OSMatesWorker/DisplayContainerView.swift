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
    // While captured, whether the Mac's system shortcuts go to the guest (ADR-0054).
    var systemShortcutsGoToGuest = false {
        didSet {
            guard systemShortcutsGoToGuest != oldValue else { return }
            NSAccessibility.post(element: self, notification: .valueChanged)
        }
    }
    private let machineName: String
    // While an agent drives a Virtualization.framework machine (ADR-0085).
    private var cover: WatchCover?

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
        cover?.frame = displayView.frame
    }

    // Over the display view, which then gets no event from hit testing.
    func cover(_ isCovered: Bool) {
        guard isCovered != (cover != nil) else { return }
        if isCovered {
            let cover = WatchCover(frame: displayView.frame)
            addSubview(cover, positioned: .above, relativeTo: displayView)
            self.cover = cover
        } else {
            cover?.removeFromSuperview()
            cover = nil
        }
        window?.invalidateCursorRects(for: self)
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
        switch (isCaptured, systemShortcutsGoToGuest) {
        case (false, _): String(localized: "Keyboard released")
        case (true, true): String(localized: "Keyboard captured; system shortcuts go to the guest")
        case (true, false): String(localized: "Keyboard captured; system shortcuts stay with the Mac")
        }
    }

    override func accessibilityHelp() -> String? {
        String(
            localized:
                "Click the display to send keys to the machine. Press Control-Option to release the keyboard. While an agent uses the machine, click, scroll or type in it to take control."
        )
    }

    override func accessibilityIdentifier() -> String { "machine-display" }

    override func isAccessibilityFocused() -> Bool {
        window?.firstResponder === displayView || window?.firstResponder === self
    }
}
