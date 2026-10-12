import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesHypervisor
import OSMatesPlatform

// Closing only hides the window: the machine keeps running, and agents still capture and control it (spike S1).
final class MachineWindow: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSMenuItemValidation {
    struct Clipboard {
        var pasteboard: SystemPasteboard
        var becameKey: () -> Void
        var resignedKey: () -> Void
        var paste: (PasteboardRead) -> Void
        var choose: (ClipboardSharing) -> Void
    }

    private var clipboard: Clipboard?
    private var clipboardItem: ClipboardToolbarItem?
    private var clipboardStatus: ClipboardStatus?
    private var pauseStatus: String?
    private var dropStatus: String?

    // With `sizing`, an engine machine's window opens as it says and its view sizes it (ADR-0044); without it, a
    // Virtualization.framework window keeps the display's proportions, as its view maps its bounds onto the whole
    // display (ADR-0011). With `clipboard`, the window has a toolbar with the Clipboard menu, the start of UI-03's.
    init(
        showing view: NSView, for spec: VirtualMachineSpec, sizing: DisplayWindowSizing? = nil,
        clipboard: Clipboard? = nil
    ) {
        self.clipboard = clipboard
        let window = NSWindow(contentRect: .zero, styleMask: Self.style, backing: .buffered, defer: false)
        super.init(window: window)
        window.title = spec.name
        window.isReleasedWhenClosed = false
        window.delegate = self
        // Showing a toolbar changes the content size, so the window is sized after it.
        if clipboard != nil {
            let toolbar = NSToolbar(identifier: "com.osmates.OSMates.machine")
            toolbar.delegate = self
            toolbar.displayMode = .iconOnly
            toolbar.allowsUserCustomization = false
            window.toolbarStyle = .unifiedCompact
            window.toolbar = toolbar
        }
        let size: NSSize
        if let sizing {
            let screen = NSScreen.main.map { window.contentRect(forFrameRect: $0.visibleFrame) }
            let opening = sizing.openingContentSize(
                screen: screen.map { DisplayWindowSizing.Size(width: $0.width, height: $0.height) })
            size = NSSize(width: opening.width, height: opening.height)
        } else {
            size = Self.contentSize(for: spec.display)
            window.contentAspectRatio = size
        }
        window.setContentSize(size)
        window.contentView = view
        window.center()
        window.initialFirstResponder = view
    }

    private static let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    // Without `activating`, the window comes forward without taking the focus from the app the person is using.
    func show(activating: Bool) {
        if activating {
            window?.makeKeyAndOrderFront(nil)
        } else {
            window?.orderFront(nil)
        }
    }

    // Why the machine waits, such as a full host volume (ADR-0046), under its name before a drop's progress; nil
    // clears it.
    func showStatus(_ status: String?) {
        pauseStatus = status
        window?.subtitle = pauseStatus ?? dropStatus ?? ""
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }

    func show(_ status: ClipboardStatus) {
        clipboardStatus = status
        clipboardItem?.show(status)
    }

    // Under the title, while files dropped on the window or dragged off it copy, and after a drop nothing took.
    func showDrop(_ text: String?) {
        dropStatus = text
        window?.subtitle = pauseStatus ?? dropStatus ?? ""
    }

    func alert(_ message: String, _ information: String) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = information
        alert.beginSheetModal(for: window)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, ClipboardToolbarItem.identifier]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard itemIdentifier == ClipboardToolbarItem.identifier else { return nil }
        let item = ClipboardToolbarItem { [weak self] sharing in self?.clipboard?.choose(sharing) }
        if let clipboardStatus {
            item.show(clipboardStatus)
        }
        clipboardItem = item
        return item
    }

    func windowDidBecomeKey(_ notification: Notification) {
        clipboard?.becameKey()
    }

    func windowDidResignKey(_ notification: Notification) {
        clipboard?.resignedKey()
    }

    // Inside the person's paste, the one read of the pasteboard macOS allows without asking.
    @objc func paste(_ sender: Any?) {
        guard let clipboard else { return }
        clipboard.paste(clipboard.pasteboard.readForPaste())
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard menuItem.action == #selector(paste(_:)) else { return true }
        return clipboardStatus.map { $0.sharing.carriesToGuest && $0.channel.isReady } ?? false
    }

    // One point per guest pixel, scaled down to fit the main screen.
    private static func contentSize(for display: DisplaySpec?) -> NSSize {
        let size = NSSize(width: display?.width ?? 1024, height: display?.height ?? 768)
        guard let visible = NSScreen.main?.visibleFrame else { return size }
        let scale = min(
            1, DisplayWindowSizing.screenShare * visible.width / size.width,
            DisplayWindowSizing.screenShare * visible.height / size.height)
        return NSSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
    }
}
