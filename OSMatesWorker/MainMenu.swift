import AppKit
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation

// The machine's actions in Machine, from the engine; what the person's keyboard, pointer, discs, clipboard, sound and
// network do in I/O, so that no menu runs past one screen. ⌘Q asks before it turns the machine off, and the menus are
// reached only while the keyboard is released (ADR-0048, ADR-0091).
enum MainMenu {
    static let machineMenu = NSUserInterfaceItemIdentifier("com.osmates.OSMates.machine")
    static let clipboardMenu = NSUserInterfaceItemIdentifier("com.osmates.OSMates.clipboard")
    static let soundMenu = NSUserInterfaceItemIdentifier("com.osmates.OSMates.sound")
    static let usbMenu = NSUserInterfaceItemIdentifier("com.osmates.OSMates.usb")
    static let cameraMenu = NSUserInterfaceItemIdentifier("com.osmates.OSMates.camera")

    @MainActor
    static func make(traits: MachineTraits, offersAppsOnly: Bool, submenuDelegate: NSMenuDelegate) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(item(with: applicationMenu()))
        menu.addItem(item(with: fileMenu()))
        menu.addItem(item(with: editMenu()))
        menu.addItem(item(with: viewMenu(offersAppsOnly: offersAppsOnly)))
        let machine = NSMenu(title: String(localized: "Machine"))
        machine.identifier = machineMenu
        machine.delegate = submenuDelegate
        menu.addItem(item(with: machine))
        menu.addItem(item(with: ioMenu(traits: traits, submenuDelegate: submenuDelegate)))
        let window = windowMenu()
        menu.addItem(item(with: window))
        NSApp.windowsMenu = window
        let help = helpMenu()
        menu.addItem(item(with: help))
        NSApp.helpMenu = help
        return menu
    }

    // Built as it opens, and as a key equivalent is looked for, so that ⌘R is Start or Resume and never Pause. The
    // window is the target, so the menu works while Network Activity is in front.
    @MainActor
    static func fillMachineMenu(_ menu: NSMenu, from commands: MachineCommands?, target: AnyObject?) {
        menu.removeAllItems()
        guard let commands else { return }
        MachineMenus.fill(menu, from: commands.actions, placement: .machineWindowMenu, target: target)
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
        add(String(localized: "About OSMates"), #selector(WorkerAppDelegate.showAbout(_:)), to: menu)
        menu.addItem(.separator())
        add(String(localized: "Hide OSMates"), #selector(NSApplication.hide(_:)), "h", to: menu)
        add(
            String(localized: "Hide Others"), #selector(NSApplication.hideOtherApplications(_:)), "h",
            [.command, .option], to: menu)
        add(String(localized: "Show All"), #selector(NSApplication.unhideAllApplications(_:)), to: menu)
        menu.addItem(.separator())
        add(String(localized: "Quit OSMates"), #selector(NSApplication.terminate(_:)), "q", to: menu)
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

    // AppKit words Show/Hide Toolbar and Enter/Exit Full Screen as the window's state is, and the window the All
    // Displays item as the mode is; ⌃⌘F stays the one window's (ADR-0226). Show Apps Only becomes Show Desktop while
    // the apps show in windows of their own, ⌃⌘A either way (ADR-0249 point 2).
    @MainActor
    private static func viewMenu(offersAppsOnly: Bool) -> NSMenu {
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
        add(
            MachineWindowWords.enterFullScreenOnAllDisplays,
            #selector(MachineWindowController.toggleFullScreenOnAllDisplays(_:)), to: menu)
        // On by default: the title and how to release stay on screen in full screen.
        add(
            String(localized: "Always Show Toolbar in Full Screen"),
            #selector(MachineWindowController.toggleToolbarInFullScreen(_:)), to: menu)
        if offersAppsOnly {
            menu.addItem(.separator())
            add(
                MachineWindowWords.showAppsOnly, #selector(MachineWindowController.toggleAppsOnly(_:)), "a",
                [.control, .command], to: menu)
        }
        return menu
    }

    // The window sets the capture items' titles as the keyboard and pointer are held, the Disc items' as a disc is in
    // (ADR-0152), and checks the radio items as the machine's settings are.
    @MainActor
    private static func ioMenu(traits: MachineTraits, submenuDelegate: NSMenuDelegate) -> NSMenu {
        let menu = NSMenu(title: String(localized: "I/O"))
        add(
            String(localized: "Capture Keyboard"), #selector(MachineWindowController.toggleKeyboardCapture(_:)),
            to: menu)
        if traits.capturesPointer {
            add(
                String(localized: "Capture Pointer"), #selector(MachineWindowController.togglePointerCapture(_:)), "p",
                [.control, .command], to: menu)
        }
        menu.addItem(.separator())
        let keys = NSMenuItem(title: SendKeysWords.menu, action: nil, keyEquivalent: "")
        keys.submenu = sendKeysMenu(traits: traits)
        menu.addItem(keys)
        if traits.hasShortcutStyles {
            let submenu = NSMenu(title: MachineText.keyboardShortcuts)
            for item in styleItems(system: traits.system) {
                submenu.addItem(item)
            }
            submenu.addItem(.separator())
            submenu.addItem(
                NSMenuItem(
                    title: MachineText.allowSystemShortcuts,
                    action: #selector(MachineWindowController.allowSystemShortcuts(_:)), keyEquivalent: ""))
            menu.addItem(item(with: submenu))
        }
        if traits.hasClipboard {
            menu.addItem(item(with: delegated(String(localized: "Clipboard"), clipboardMenu, submenuDelegate)))
        }
        if traits.hasSound {
            menu.addItem(item(with: delegated(String(localized: "Sound"), soundMenu, submenuDelegate)))
        }
        if traits.hasCamera {
            menu.addItem(item(with: delegated(String(localized: "Camera"), cameraMenu, submenuDelegate)))
        }
        menu.addItem(item(with: discMenu()))
        menu.addItem(item(with: delegated(String(localized: "USB Devices"), usbMenu, submenuDelegate)))
        menu.addItem(.separator())
        menu.addItem(item(with: networkAccessMenu()))
        return menu
    }

    // Filled by the window as it opens, the same way as the toolbar item's menu, and enabled by the machine's state
    // rather than by validation.
    private static func delegated(
        _ title: String, _ identifier: NSUserInterfaceItemIdentifier, _ delegate: NSMenuDelegate
    )
        -> NSMenu
    {
        let menu = NSMenu(title: title)
        menu.identifier = identifier
        menu.delegate = delegate
        menu.autoenablesItems = false
        return menu
    }

    // The window titles them Change Disc… with a disc in, and Eject with its name (ADR-0152).
    @MainActor
    private static func discMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Disc"))
        for action in [MachineAction.insertDisc, .ejectDisc] {
            let item = NSMenuItem(
                title: action.title, action: #selector(MachineMenuActions.performMachineAction(_:)),
                keyEquivalent: "")
            item.representedObject = action.rawValue
            item.toolTip = action.help
            menu.addItem(item)
        }
        return menu
    }

    // The three modes as radio items, the pane where the rules are, and what the filter decided. Choosing Allowed
    // Destinations Only for a run on the direct path asks first, which costs it speed (ADR-0086 decision 6).
    @MainActor
    private static func networkAccessMenu() -> NSMenu {
        let menu = NSMenu(title: MachineText.networkAccess)
        for mode in EgressMode.allCases {
            let item = NSMenuItem(
                title: MachineText.mode(mode), action: #selector(MachineWindowController.chooseNetworkAccess(_:)),
                keyEquivalent: "")
            item.representedObject = mode.rawValue
            menu.addItem(item)
        }
        menu.addItem(.separator())
        add(
            String(localized: "Edit Allowed Destinations…"),
            #selector(MachineWindowController.editAllowedDestinations(_:)), to: menu)
        add(
            String(localized: "Show Network Activity"), #selector(MachineWindowController.showNetworkActivity(_:)),
            to: menu)
        return menu
    }

    // Groups apart, then the keys a Mac keyboard lacks in a submenu; the toolbar's Keys menu ends with the window's
    // keyboard shortcuts.
    @MainActor
    static func sendKeysMenu(traits: MachineTraits, withStyles: Bool = false) -> NSMenu {
        let menu = NSMenu(title: SendKeysWords.menu)
        for (index, group) in traits.sendKeys.enumerated() {
            if index > 0 {
                menu.addItem(.separator())
            }
            for keys in group {
                menu.addItem(item(for: keys, system: traits.system))
            }
        }
        if !traits.lackingKeys.isEmpty {
            let lacking = NSMenu(title: SendKeysWords.lacking)
            for keys in traits.lackingKeys {
                lacking.addItem(item(for: keys, system: traits.system))
            }
            let item = NSMenuItem(title: SendKeysWords.lacking, action: nil, keyEquivalent: "")
            item.submenu = lacking
            menu.addItem(.separator())
            menu.addItem(item)
        }
        if withStyles, traits.hasShortcutStyles {
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: MachineText.keyboardShortcuts))
            for item in styleItems(system: traits.system) {
                menu.addItem(item)
            }
        }
        return menu
    }

    @MainActor
    private static func item(for keys: SendKeys, system: GuestOperatingSystem?) -> NSMenuItem {
        let item = NSMenuItem(
            title: SendKeysWords.title(keys), action: #selector(MachineWindowController.sendKeys(_:)),
            keyEquivalent: "")
        item.representedObject = keys
        item.toolTip = SendKeysWords.help(keys, system: system)
        return item
    }

    // Radio items, which the window checks as its machine's style is.
    @MainActor
    private static func styleItems(system: GuestOperatingSystem?) -> [NSMenuItem] {
        ShortcutProfile.allCases.map { profile in
            let item = NSMenuItem(
                title: MachineText.shortcuts(profile),
                action: #selector(MachineWindowController.chooseShortcuts(_:)), keyEquivalent: "")
            item.representedObject = profile.rawValue
            item.toolTip = MachineText.shortcutsHelp(profile, system: system)
            return item
        }
    }

    private static func windowMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Window"))
        add(String(localized: "Minimize"), #selector(NSWindow.performMiniaturize(_:)), "m", to: menu)
        add(String(localized: "Zoom"), #selector(NSWindow.performZoom(_:)), to: menu)
        menu.addItem(.separator())
        add(String(localized: "Bring All to Front"), #selector(NSApplication.arrangeInFront(_:)), to: menu)
        return menu
    }

    // The guide on the web, as the app's Help menu opens it (ADR-0087).
    private static func helpMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Help"))
        add(String(localized: "OSMates Help"), #selector(WorkerAppDelegate.openGuide(_:)), "?", to: menu)
        return menu
    }
}
