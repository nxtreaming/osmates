import AppKit
import OSMatesDomain

// How a Windows machine's clipboard meets the Mac's, in the toolbar and in Machine > Clipboard (ADR-0045).
final class ClipboardToolbarItem: NSMenuToolbarItem {
    static let identifier = NSToolbarItem.Identifier("com.osmates.OSMates.clipboard")

    private let choose: (ClipboardSharing) -> Void

    init(choose: @escaping (ClipboardSharing) -> Void) {
        self.choose = choose
        super.init(itemIdentifier: Self.identifier)
        label = String(localized: "Clipboard")
        paletteLabel = String(localized: "Clipboard")
        toolTip = String(localized: "How this machine’s clipboard meets the Mac’s")
        image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: String(localized: "Clipboard"))
        show(ClipboardStatus(sharing: .off, channel: .off))
    }

    func show(_ status: ClipboardStatus) {
        menu = Self.menu(for: status, target: self, action: #selector(chose(_:)))
    }

    // The choices, then what the channel does, as lines that do nothing.
    static func menu(for status: ClipboardStatus, target: AnyObject, action: Selector) -> NSMenu {
        let menu = NSMenu(title: String(localized: "Clipboard"))
        // Autoenabling would ignore isEnabled and enable the status lines, which have no action.
        menu.autoenablesItems = false
        for sharing in ClipboardSharing.allCases {
            let item = NSMenuItem(title: MachineText.clipboard(sharing), action: action, keyEquivalent: "")
            item.target = target
            item.representedObject = sharing.rawValue
            item.state = status.sharing == sharing ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        for line in MachineText.clipboardLines(status) {
            let item = NSMenuItem(title: line, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        return menu
    }

    @objc private func chose(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let sharing = ClipboardSharing(rawValue: raw) else {
            return
        }
        choose(sharing)
    }
}
