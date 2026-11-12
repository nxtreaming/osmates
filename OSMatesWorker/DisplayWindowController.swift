import AppKit
import OSMatesDomain
import OSMatesHypervisor
import OSMatesInterface
import OSMatesPresentation

// A Windows machine's display after the first, in a window of its own with the machine window's toolbar, whose items
// and the menus act on the machine through that window's controller (ADR-0188). It shows the display at the guest's
// size, letterboxed, and asks the guest for no size; typing and the pointer stay with the machine's window.
final class DisplayWindowController: NSWindowController, NSWindowDelegate {
    let index: Int
    private weak var machine: MachineWindowController?
    private let container: DisplayContainerView
    private let scale: Int
    // A window without a saved frame takes the size the guest first draws at.
    private var fitsFirstSize = false
    // The person closed the window.
    var closed: (Int) -> Void = { _ in }

    init(display: FurtherDisplay, machine: MachineWindowController) {
        index = display.index
        self.machine = machine
        let spec = machine.model.spec
        scale = spec.display?.scale ?? 1
        let size = spec.display ?? DisplaySpec(width: 1024, height: 768)
        let window = NSWindow(
            contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered,
            defer: false)
        container = DisplayContainerView(
            displaying: display.view, focusing: display.view, width: size.width, height: size.height,
            machineName: spec.name)
        super.init(window: window)
        window.title = MachineWindowWords.displayTitle(machine: spec.name, display: index)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.delegate = self
        window.toolbarStyle = .unified
        window.toolbar = machine.makeToolbar()
        window.contentView = container
        container.toolTip = MachineWindowWords.displayHelp(machine: spec.name)
        window.contentMinSize = NSSize(width: 320, height: 240)
        let frameName = "OSMates machine \(spec.id) display \(index)"
        fitsFirstSize = !window.setFrameUsingName(frameName)
        if fitsFirstSize {
            fit(width: size.width, height: size.height)
            window.center()
        }
        window.setFrameAutosaveName(frameName)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    // Each size the guest draws the display at; the first sizes a window with no saved frame.
    func shows(width: Int, height: Int) {
        container.displaySize = (width, height)
        if fitsFirstSize {
            fit(width: width, height: height)
            window?.center()
            fitsFirstSize = false
        }
    }

    // The display's points at the machine's scale, fitted into 80% of the screen, as the machine's window opens.
    private func fit(width: Int, height: Int) {
        guard let window else { return }
        let points = NSSize(width: Double(width) / Double(scale), height: Double(height) / Double(scale))
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame.size ?? points
        let shrink = min(1, visible.width * 0.8 / points.width, visible.height * 0.8 / points.height)
        window.setContentSize(
            NSSize(width: (points.width * shrink).rounded(), height: (points.height * shrink).rounded()))
    }

    func show() {
        window?.orderFront(nil)
    }

    func hide() {
        window?.orderOut(nil)
    }

    // The menus' actions that this window lacks reach the machine's window, as its toolbar's do.
    override func supplementalTarget(forAction action: Selector, sender: Any?) -> Any? {
        if let machine, machine.responds(to: action) {
            return machine
        }
        return super.supplementalTarget(forAction: action, sender: sender)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        closed(index)
        return false
    }
}
