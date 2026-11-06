import AppKit
import OSMatesDomain
import OSMatesPresentation

// ⌘Q asks before it turns the machine off, and reaches the menu only while the keyboard is released (ADR-0048,
// ADR-0091).
enum MainMenu {
    @MainActor
    static func make(traits: MachineTraits, submenuDelegate: NSMenuDelegate) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(item(with: applicationMenu()))
        menu.addItem(item(with: fileMenu()))
        menu.addItem(item(with: editMenu()))
        menu.addItem(item(with: viewMenu()))
        menu.addItem(item(with: machineMenu(traits: traits, submenuDelegate: submenuDelegate)))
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
        // On by default: the title and how to release stay on screen in full screen.
        add(
            String(localized: "Always Show Toolbar in Full Screen"),
            #selector(MachineWindowController.toggleToolbarInFullScreen(_:)), to: menu)
        return menu
    }

    @MainActor
    private static func machineMenu(traits: MachineTraits, submenuDelegate: NSMenuDelegate) -> NSMenu {
        let menu = NSMenu(title: String(localized: "Machine"))
        add(String(localized: "Start"), #selector(MachineWindowController.startMachine(_:)), "r", to: menu)
        // Shown in Start's place while Option is down (ADR-0114).
        if traits.hasBasicDisplayStart {
            add(
                String(localized: "Start with Basic Display"),
                #selector(MachineWindowController.startMachineOnBasicDisplay(_:)), "r", [.command, .option], to: menu)
            menu.items.last?.isAlternate = true
        }
        add(String(localized: "Pause"), #selector(MachineWindowController.pauseOrResume(_:)), to: menu)
        add(String(localized: "Suspend"), #selector(MachineWindowController.suspendMachine(_:)), to: menu)
        add(
            String(localized: "Shut Down"), #selector(MachineWindowController.shutDownMachine(_:)), "r",
            [.command, .shift], to: menu)
        add(String(localized: "Force Stop…"), #selector(MachineWindowController.forceStopMachine(_:)), to: menu)
        // No key equivalents, so the guest keeps its keys (ADR-0086).
        add(String(localized: "Restart"), #selector(MachineWindowController.restartMachine(_:)), to: menu)
        menu.addItem(item(with: networkAccessMenu()))
        menu.addItem(.separator())
        add(String(localized: "Take Snapshot…"), #selector(MachineWindowController.takeSnapshot(_:)), to: menu)
        add(String(localized: "Show Snapshots"), #selector(MachineWindowController.showSnapshots(_:)), to: menu)
        menu.addItem(.separator())
        // The window sets their titles: Change Disc… with a disc in, Eject with its name (ADR-0152).
        add(MachineText.insertDisc(changing: false), #selector(MachineWindowController.insertDisc(_:)), to: menu)
        add(MachineText.eject(nil), #selector(MachineWindowController.ejectDisc(_:)), to: menu)
        menu.addItem(.separator())
        add(
            String(localized: "Machine Settings…"), #selector(MachineWindowController.showMachineSettings(_:)),
            to: menu)
        add(
            String(localized: "Show Agent Activity"), #selector(MachineWindowController.showAgentActivity(_:)),
            to: menu)
        add(String(localized: "Show Recordings"), #selector(MachineWindowController.showRecordings(_:)), to: menu)
        menu.addItem(.separator())
        add(String(localized: "Take Control"), #selector(MachineWindowController.takeControl(_:)), to: menu)
        add(String(localized: "Resume Agent"), #selector(MachineWindowController.resumeAgent(_:)), to: menu)
        add(String(localized: "End Agent Session"), #selector(MachineWindowController.endAgentSession(_:)), to: menu)
        add(String(localized: "Undo Agent Session…"), #selector(MachineWindowController.undoAgentSession(_:)), to: menu)
        menu.addItem(.separator())
        let keys = NSMenuItem(title: String(localized: "Send Keys"), action: nil, keyEquivalent: "")
        keys.submenu = sendKeysMenu(traits: traits)
        menu.addItem(keys)
        if traits.hasClipboard {
            let clipboard = NSMenuItem(title: String(localized: "Clipboard"), action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: String(localized: "Clipboard"))
            submenu.delegate = submenuDelegate
            clipboard.submenu = submenu
            menu.addItem(clipboard)
        }
        if traits.hasSound {
            let sound = NSMenuItem(title: String(localized: "Sound"), action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: String(localized: "Sound"))
            submenu.identifier = SoundToolbarItem.menuIdentifier
            submenu.delegate = submenuDelegate
            sound.submenu = submenu
            menu.addItem(sound)
        }
        if traits.hasShortcutStyles {
            let shortcuts = NSMenuItem(title: MachineText.keyboardShortcuts, action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: MachineText.keyboardShortcuts)
            for item in styleItems(system: traits.system) {
                submenu.addItem(item)
            }
            submenu.addItem(.separator())
            submenu.addItem(
                NSMenuItem(
                    title: MachineText.allowSystemShortcuts,
                    action: #selector(MachineWindowController.allowSystemShortcuts(_:)), keyEquivalent: ""))
            shortcuts.submenu = submenu
            menu.addItem(shortcuts)
        }
        menu.addItem(.separator())
        add(
            String(localized: "Capture Keyboard"), #selector(MachineWindowController.toggleKeyboardCapture(_:)),
            to: menu)
        if traits.capturesPointer {
            add(
                String(localized: "Capture Pointer"), #selector(MachineWindowController.togglePointerCapture(_:)), "p",
                [.control, .command], to: menu)
        }
        return menu
    }

    // The three modes as radio items, the pane where the rules are, and what the filter decided.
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
        let menu = NSMenu(title: String(localized: "Send Keys"))
        for (index, group) in traits.sendKeys.enumerated() {
            if index > 0 {
                menu.addItem(.separator())
            }
            for keys in group {
                menu.addItem(item(for: keys, system: traits.system))
            }
        }
        if !traits.lackingKeys.isEmpty {
            let lacking = NSMenu(title: MachineText.lackingKeys)
            for keys in traits.lackingKeys {
                lacking.addItem(item(for: keys, system: traits.system))
            }
            let item = NSMenuItem(title: MachineText.lackingKeys, action: nil, keyEquivalent: "")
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
            title: MachineText.keys(keys), action: #selector(MachineWindowController.sendKeys(_:)), keyEquivalent: "")
        item.representedObject = keys
        item.toolTip = MachineText.keysHelp(keys, system: system)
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
}
