import AppKit
import OSMatesDomain

// Only a Windows guest gets Edit > Paste: a Virtualization.framework machine keeps ⌘V for its guest (ADR-0045).
enum MainMenu {
    static func make(for spec: VirtualMachineSpec) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(item(with: applicationMenu()))
        if spec.guestSystem == .windows {
            menu.addItem(item(with: editMenu()))
        }
        return menu
    }

    private static func item(with submenu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    // Without key equivalents: ⌘Q and ⌘H typed in a guest's window are the guest's, and quitting stops the machine.
    private static func applicationMenu() -> NSMenu {
        let menu = NSMenu(title: "OSMates")
        menu.addItem(withTitle: "Hide OSMates", action: #selector(NSApplication.hide(_:)), keyEquivalent: "")
        menu.addItem(
            withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "")
        menu.addItem(
            withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit OSMates", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        return menu
    }

    private static func editMenu() -> NSMenu {
        let menu = NSMenu(title: "Edit")
        menu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        return menu
    }
}
