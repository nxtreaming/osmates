import AppKit
import OSMatesInterface
import OSMatesPresentation

// After a release this holds the focus and drops keys, without the beep of a view that takes none (ADR-0048).
final class DisplayContainerView: NSView {
    let displayView: NSView
    // The display view, or the view in it that takes the person's input.
    let focusView: NSView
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
    var holdsPointer = false {
        didSet {
            guard holdsPointer != oldValue else { return }
            NSAccessibility.post(element: self, notification: .valueChanged)
        }
    }
    var offersCapturePointer = false
    // A paused machine's state page, in the display's place: VoiceOver reads it and Full Keyboard Access reaches its
    // button, which a child window over the display left out (ADR-0048).
    var page: NSView? {
        didSet {
            guard page !== oldValue else { return }
            oldValue?.removeFromSuperview()
            if let page {
                page.frame = bounds
                page.autoresizingMask = [.width, .height]
                addSubview(page)
            }
            displayView.isHidden = page != nil
            cover?.isHidden = page != nil
            NSAccessibility.post(element: self, notification: .layoutChanged)
        }
    }
    private let machineName: String
    // While an agent drives a Virtualization.framework machine (ADR-0085).
    private var cover: WatchCover?

    init(displaying view: NSView, focusing focusView: NSView, width: Int, height: Int, machineName: String) {
        displayView = view
        self.focusView = focusView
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

    // Whether a point of the window is on the display, not its bars or the page.
    func showsDisplay(at windowPoint: NSPoint) -> Bool {
        page == nil && displayView.frame.contains(convert(windowPoint, from: nil))
    }

    override func isAccessibilityElement() -> Bool { page == nil }

    override func accessibilityRole() -> NSAccessibility.Role? { .group }

    override func accessibilityLabel() -> String? {
        String(localized: "Display of \(machineName)")
    }

    override func accessibilityValue() -> Any? {
        switch (isCaptured, holdsPointer, systemShortcutsGoToGuest) {
        case (false, _, _): String(localized: "Keyboard released")
        case (true, true, _): String(localized: "Keyboard and pointer captured")
        case (true, false, true): String(localized: "Keyboard captured; system shortcuts go to the guest")
        case (true, false, false): String(localized: "Keyboard captured; system shortcuts stay with the Mac")
        }
    }

    // VoiceOver keeps Control-Option for itself, so the help names the menu then (ADR-0048).
    override func accessibilityHelp() -> String? {
        MachineWindowWords.displayHelp(
            releasesWithChord: !NSWorkspace.shared.isVoiceOverEnabled, offersCapturePointer: offersCapturePointer)
    }

    override func accessibilityIdentifier() -> String { "machine-display" }

    override func isAccessibilityFocused() -> Bool {
        window?.firstResponder === focusView || window?.firstResponder === self
    }
}
