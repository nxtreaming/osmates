import AppKit
import OSMatesDomain
import OSMatesInterface

// How a Windows or Linux machine's clipboard meets the Mac's, with the same menu as I/O > Clipboard (ADR-0045).
final class ClipboardToolbarItem: NSMenuToolbarItem {
    static let identifier = NSToolbarItem.Identifier("com.osmates.OSMates.clipboard")

    private weak var menuTarget: AnyObject?

    init(target: AnyObject) {
        menuTarget = target
        super.init(itemIdentifier: Self.identifier)
        label = String(localized: "Clipboard")
        paletteLabel = String(localized: "Clipboard")
        toolTip = String(localized: "How this machine’s clipboard meets the Mac’s")
        image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: String(localized: "Clipboard"))
        show(nil, canChoose: false)
    }

    func show(_ status: ClipboardStatus?, canChoose: Bool, isAgentSandbox: Bool = false) {
        let menu = NSMenu(title: String(localized: "Clipboard"))
        menu.autoenablesItems = false
        MachineMenus.fillClipboard(
            menu, status: status, canChoose: canChoose, isAgentSandbox: isAgentSandbox, target: menuTarget)
        self.menu = menu
    }
}
