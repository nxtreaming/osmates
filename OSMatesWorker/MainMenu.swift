import AppKit
import OSMatesPresentation

// Quit has no shortcut until UI-11 asks first, since quitting stops the machine (ADR-0048).
enum MainMenu {
    @MainActor
    static func make(traits: MachineTraits, clipboardDelegate: NSMenuDelegate) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(item(with: applicationMenu()))
        menu.addItem(item(with: fileMenu()))
        menu.addItem(item(with: editMenu()))
        menu.addItem(item(with: viewMenu()))
        menu.addItem(item(with: machineMenu(traits: traits, clipboardDelegate: clipboardDelegate)))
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

    private static func applicationMenu() -> NSMenu {
        let menu = NSMenu(title: "OSMates")
        add(
            String(localized: "About OSMates"), #selector(NSApplication.orderFrontStandardAboutPanel(_:)), to: menu)
        menu.addItem(.separator())
        add(String(localized: "Hide OSMates"), #selector(NSApplication.hide(_:)), "h", to: menu)
        add(
            String(localized: "Hide Others"), #selector(NSApplication.hideOtherApplications(_:)), "h",
            [.command, .option], to: menu)
        add(String(localized: "Show All"), #selector(NSApplication.unhideAllApplications(_:)), to: menu)
        menu.addItem(.separator())
        add(String(localized: "Quit OSMates"), #selector(NSApplication.terminate(_:)), to: menu)
        return menu
    }

    private static func fileMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "File"))
        add(String(localized: "Close Window"), #selector(NSWindow.performClose(_:)), "w", to: menu)
        return menu
    }

    private static func editMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Edit"))
        add(String(localized: "Undo"), Selector(("undo:")), "z", to: menu)
        add(String(localized: "Redo"), Selector(("redo:")), "z", [.command, .shift], to: menu)
        menu.addItem(.separator())
        add(String(localized: "Cut"), #selector(NSText.cut(_:)), "x", to: menu)
        add(String(localized: "Copy"), #selector(NSText.copy(_:)), "c", to: menu)
        add(String(localized: "Paste"), #selector(NSText.paste(_:)), "v", to: menu)
        add(String(localized: "Delete"), #selector(NSText.delete(_:)), to: menu)
        add(String(localized: "Select All"), #selector(NSText.selectAll(_:)), "a", to: menu)
        return menu
    }

    // AppKit words Show/Hide Toolbar and Enter/Exit Full Screen as the window's state is.
    private static func viewMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "View"))
        add(
            String(localized: "Show Toolbar"), #selector(NSWindow.toggleToolbarShown(_:)), "t", [.command, .option],
            to: menu)
        add(
            String(localized: "Customize Toolbar…"), #selector(NSWindow.runToolbarCustomizationPalette(_:)), to: menu)
        menu.addItem(.separator())
        add(
            String(localized: "Enter Full Screen"), #selector(NSWindow.toggleFullScreen(_:)), "f",
            [.command, .control], to: menu)
        return menu
    }

    @MainActor
    private static func machineMenu(traits: MachineTraits, clipboardDelegate: NSMenuDelegate) -> NSMenu {
        let menu = NSMenu(title: String(localized: "Machine"))
        add(String(localized: "Start"), #selector(MachineWindowController.startMachine(_:)), "r", to: menu)
        add(String(localized: "Pause"), #selector(MachineWindowController.pauseOrResume(_:)), to: menu)
        add(
            String(localized: "Shut Down"), #selector(MachineWindowController.shutDownMachine(_:)), "r",
            [.command, .shift], to: menu)
        add(String(localized: "Force Stop…"), #selector(MachineWindowController.forceStopMachine(_:)), to: menu)
        menu.addItem(.separator())
        add(String(localized: "Take Snapshot…"), #selector(MachineWindowController.takeSnapshot(_:)), to: menu)
        menu.addItem(.separator())
        let keys = NSMenuItem(title: String(localized: "Send Keys"), action: nil, keyEquivalent: "")
        keys.submenu = sendKeysMenu(traits: traits)
        menu.addItem(keys)
        if traits.hasClipboard {
            let clipboard = NSMenuItem(title: String(localized: "Clipboard"), action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: String(localized: "Clipboard"))
            submenu.delegate = clipboardDelegate
            clipboard.submenu = submenu
            menu.addItem(clipboard)
        }
        menu.addItem(.separator())
        add(
            String(localized: "Capture Keyboard"), #selector(MachineWindowController.toggleKeyboardCapture(_:)),
            to: menu)
        return menu
    }

    @MainActor
    static func sendKeysMenu(traits: MachineTraits) -> NSMenu {
        let menu = NSMenu(title: String(localized: "Send Keys"))
        for (index, keys) in traits.sendKeys.enumerated() {
            let item = NSMenuItem(
                title: MachineText.keys(keys), action: #selector(MachineWindowController.sendKeys(_:)),
                keyEquivalent: "")
            item.representedObject = index
            item.toolTip = MachineText.keysHelp(keys, system: traits.system)
            menu.addItem(item)
        }
        return menu
    }

    private static func windowMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Window"))
        add(String(localized: "Minimize"), #selector(NSWindow.performMiniaturize(_:)), "m", to: menu)
        add(String(localized: "Zoom"), #selector(NSWindow.performZoom(_:)), to: menu)
        menu.addItem(.separator())
        add(String(localized: "Bring All to Front"), #selector(NSApplication.arrangeInFront(_:)), to: menu)
        return menu
    }
}
