import AppKit

// A launcher's menus: the app's, Edit with Paste alone, View with Show Desktop, and Window with Minimize, Close and the
// guest app's windows. The guest's own menus are in its windows (ADR-0249 point 12).
enum LauncherMenu {
    static func make(appName: String) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(item(with: applicationMenu(appName)))
        menu.addItem(item(with: editMenu()))
        menu.addItem(item(with: viewMenu()))
        let window = windowMenu()
        menu.addItem(item(with: window))
        NSApp.windowsMenu = window
        return menu
    }

    private static func item(with submenu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    private static func add(
        _ title: String, _ action: Selector?, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = [.command],
        to menu: NSMenu
    ) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        menu.addItem(item)
    }

    private static func applicationMenu(_ name: String) -> NSMenu {
        let menu = NSMenu(title: name)
        add(String(localized: "Hide \(name)"), #selector(NSApplication.hide(_:)), "h", to: menu)
        add(
            String(localized: "Hide Others"), #selector(NSApplication.hideOtherApplications(_:)), "h",
            [.command, .option], to: menu)
        add(String(localized: "Show All"), #selector(NSApplication.unhideAllApplications(_:)), to: menu)
        menu.addItem(.separator())
        add(String(localized: "Quit \(name)"), #selector(NSApplication.terminate(_:)), "q", to: menu)
        return menu
    }

    private static func editMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Edit"))
        add(String(localized: "Paste"), #selector(LauncherAppDelegate.paste(_:)), "v", to: menu)
        return menu
    }

    private static func viewMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "View"))
        add(
            String(localized: "Show Desktop"), #selector(LauncherAppDelegate.showDesktop(_:)), "a",
            [.command, .control],
            to: menu)
        return menu
    }

    // AppKit lists the windows below these.
    private static func windowMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Window"))
        add(String(localized: "Minimize"), #selector(NSWindow.performMiniaturize(_:)), "m", to: menu)
        // No Command-W: the guest's app takes it.
        add(String(localized: "Close"), #selector(NSWindow.performClose(_:)), to: menu)
        menu.addItem(.separator())
        add(String(localized: "Bring All to Front"), #selector(NSApplication.arrangeInFront(_:)), to: menu)
        return menu
    }
}
