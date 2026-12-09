import AppKit
import Metal
import OSMatesSeamlessWire

// One guest window as a Mac window: borderless, at the guest window's outer rectangle, drawn by the guest with its own
// title bar (ADR-0249 point 8). Minimize and Close ask the guest, whose next list minimises or closes it here.
@MainActor
public final class SeamlessWindow: NSWindow {
    public let id: UInt64
    public let seamlessView: SeamlessContentView
    var takesKey = false
    var act: (WireWindowAction) -> Void = { _ in }

    init(id: UInt64, device: (any MTLDevice)?) {
        self.id = id
        seamlessView = SeamlessContentView(id: id, device: device)
        super.init(
            contentRect: .zero, styleMask: [.borderless, .miniaturizable, .resizable], backing: .buffered, defer: false)
        contentView = seamlessView
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        // Clear pixels would pass the pointer to what is under them.
        ignoresMouseEvents = false
        collectionBehavior = [.fullScreenNone]
        tabbingMode = .disallowed
        isReleasedWhenClosed = false
        // The guest animates its own windows.
        animationBehavior = .none
    }

    public override var canBecomeKey: Bool { takesKey }

    public override var canBecomeMain: Bool { takesKey }

    public override func performMiniaturize(_ sender: Any?) {
        act(.minimize)
    }

    public override func performClose(_ sender: Any?) {
        act(.close)
    }
}
