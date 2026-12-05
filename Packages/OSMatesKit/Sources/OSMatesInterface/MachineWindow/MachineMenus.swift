import AppKit
import OSMatesDomain
import OSMatesPresentation

// What the window's menus send: each of the engine's actions through one selector, the clipboard's choice and the
// sound's two switches.
@MainActor
@objc public protocol MachineMenuActions {
    func performMachineAction(_ sender: NSMenuItem)
    func chooseClipboard(_ sender: NSMenuItem)
    func toggleMute(_ sender: NSMenuItem)
    func toggleMicrophone(_ sender: NSMenuItem)
    func toggleCamera(_ sender: NSMenuItem)
    func toggleUSBDevice(_ sender: NSMenuItem)
    func openUSBSettings(_ sender: NSMenuItem)
}

// The machine window's menus as the engine and the machine's state make them: Machine and the Dock menu from their
// placements, and Clipboard and Sound once for I/O and the toolbar alike (ADR-0048).
@MainActor
public enum MachineMenus {
    // The placement's groups between separators, each item titled by its action, with Start's Option alternate where
    // the engine gives one. The Machine menu keeps today's keys: ⌘R for Start or Resume, never Pause, ⌥⌘R for Start
    // with Basic Display or Start in Recovery, ⇧⌘R for Shut Down and ⌥⌘, for Machine Settings….
    public static func fill(
        _ menu: NSMenu, from actions: MachineActions, placement: ActionPlacement, target: AnyObject?
    ) {
        for (index, group) in actions.items(in: placement).enumerated() {
            if index > 0 {
                menu.addItem(.separator())
            }
            for item in group {
                menu.addItem(self.item(item.action, target: target, keys: placement == .machineWindowMenu))
                for alternate in item.alternates {
                    let shown = self.item(alternate.action, target: target, keys: placement == .machineWindowMenu)
                    shown.isAlternate = true
                    menu.addItem(shown)
                }
            }
        }
    }

    public static func item(_ action: MachineAction, target: AnyObject?, keys: Bool = false) -> NSMenuItem {
        let item = NSMenuItem(
            title: action.title, action: #selector(MachineMenuActions.performMachineAction(_:)), keyEquivalent: "")
        item.target = target
        item.representedObject = action.rawValue
        item.toolTip = action.help
        item.setAccessibilityIdentifier("machine.\(action.rawValue)")
        if keys, let (key, modifiers) = keyEquivalent(of: action) {
            item.keyEquivalent = key
            item.keyEquivalentModifierMask = modifiers
        }
        return item
    }

    public static func action(of item: NSMenuItem) -> MachineAction? {
        (item.representedObject as? String).flatMap(MachineAction.init(rawValue:))
    }

    static func keyEquivalent(of action: MachineAction) -> (String, NSEvent.ModifierFlags)? {
        switch action {
        case .start, .resume: ("r", [.command])
        case .startWithBasicDisplay, .startInRecovery: ("r", [.command, .option])
        case .shutDown: ("r", [.command, .shift])
        case .openSettings: (",", [.command, .option])
        default: nil
        }
    }

    // MARK: - Clipboard (ADR-0045)

    // Off, Mac to Machine, Machine to Mac and Both Ways, checked as the machine has it and on while it runs or is
    // paused, then under Status what the channel does, and under Last Copy what it carried and what it left out. The
    // menu does not enable its items by itself: its lines have no action. An agent sandbox's clipboard stays off
    // (ADR-0082 point 12).
    public static func fillClipboard(
        _ menu: NSMenu, status: ClipboardStatus?, canChoose: Bool, isAgentSandbox: Bool = false, target: AnyObject?
    ) {
        menu.removeAllItems()
        for sharing in ClipboardSharing.allCases {
            let item = NSMenuItem(
                title: sharing.title, action: #selector(MachineMenuActions.chooseClipboard(_:)), keyEquivalent: "")
            item.target = target
            item.representedObject = sharing.rawValue
            item.state = status?.sharing == sharing ? .on : .off
            item.isEnabled = canChoose && status != nil && (sharing == .off || !isAgentSandbox)
            menu.addItem(item)
        }
        if isAgentSandbox {
            menu.addItem(
                line(String(localized: "An agent sandbox shares no clipboard with this Mac.", bundle: .module)))
        }
        guard let status else { return }
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: ClipboardWords.statusHeader))
        menu.addItem(line(ClipboardWords.channel(status.channel)))
        guard let carry = status.lastCarry else { return }
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: ClipboardWords.lastCopyHeader))
        menu.addItem(line(ClipboardWords.lastCopy(carry)))
        for leftOut in carry.leftOut {
            menu.addItem(line(ClipboardWords.leftOut(leftOut)))
        }
    }

    public static func clipboardChoice(of item: NSMenuItem) -> ClipboardSharing? {
        (item.representedObject as? String).flatMap(ClipboardSharing.init(rawValue:))
    }

    // MARK: - USB devices (ADR-0191)

    // Each device given to OSMates, checked while the machine has it, and the menu that gives devices when there is
    // none; USB Settings… opens the pane. A refused device says why under its name.
    public static func fillUSB(_ menu: NSMenu, listing: USBDeviceListing?, target: AnyObject?) {
        menu.removeAllItems()
        if let listing, listing.availability != .ready {
            menu.addItem(line(listing.availability.sentence))
        }
        for entry in listing?.devices ?? [] {
            let item = NSMenuItem(
                title: entry.label, action: #selector(MachineMenuActions.toggleUSBDevice(_:)), keyEquivalent: "")
            item.target = target
            item.representedObject = NSNumber(value: entry.device.registryID)
            item.state = entry.attached ? .on : .off
            item.setAccessibilityValue(entry.attached ? 1 : 0)
            item.isEnabled = listing?.availability == .ready && (entry.attached || entry.refusal == nil)
            if let refusal = entry.refusal {
                item.subtitle = USBWords.refusal(refusal)
            } else if !entry.attached, let warning = entry.warnings.first {
                item.subtitle = warning.sentence
            }
            menu.addItem(item)
        }
        if listing?.pointsToAccessoriesMenu ?? true {
            menu.addItem(
                line(
                    String(
                        localized:
                            "Choose a device for OSMates in the Virtual Machine Accessories menu in the menu bar.",
                        bundle: .module)))
        }
        menu.addItem(.separator())
        let settings = NSMenuItem(
            title: String(localized: "USB Settings…", bundle: .module),
            action: #selector(MachineMenuActions.openUSBSettings(_:)), keyEquivalent: "")
        settings.target = target
        menu.addItem(settings)
    }

    public static func usbDevice(of item: NSMenuItem) -> UInt64? {
        (item.representedObject as? NSNumber)?.uint64Value
    }

    // MARK: - Sound (ADR-0099, ADR-0144)

    // Mute and Microphone, checked as the machine has them, then under Status what the Mac does with each. Where
    // osmatesd takes no change of the machine's sound, the two only show it.
    public static func fillSound(_ menu: NSMenu, report: SoundReport?, changes: Bool, target: AnyObject?) {
        menu.removeAllItems()
        let mute = NSMenuItem(
            title: String(localized: "Mute", bundle: .module), action: #selector(MachineMenuActions.toggleMute(_:)),
            keyEquivalent: "")
        mute.target = target
        mute.state = report?.settings.muted ?? true ? .on : .off
        // XCUITest reads no menu item's checkmark.
        mute.setAccessibilityValue(mute.state == .on ? 1 : 0)
        mute.isEnabled = report != nil && changes
        mute.setAccessibilityIdentifier("machine.sound.mute")
        menu.addItem(mute)
        let microphone = NSMenuItem(
            title: String(localized: "Microphone", bundle: .module),
            action: #selector(MachineMenuActions.toggleMicrophone(_:)), keyEquivalent: "")
        microphone.target = target
        microphone.state = report?.settings.microphone == true ? .on : .off
        microphone.setAccessibilityValue(microphone.state == .on ? 1 : 0)
        microphone.isEnabled = report != nil && changes
        microphone.setAccessibilityIdentifier("machine.sound.microphone")
        menu.addItem(microphone)
        guard let report else { return }
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: String(localized: "Status", bundle: .module)))
        for text in SoundWords.lines(report) {
            menu.addItem(line(text))
        }
    }

    // MARK: - Camera (ADR-0198)

    // Camera, checked while the machine has it, then under Status what the Mac's camera does for it.
    public static func fillCamera(_ menu: NSMenu, report: CameraReport?, target: AnyObject?) {
        menu.removeAllItems()
        let camera = NSMenuItem(
            title: String(localized: "Camera", bundle: .module),
            action: #selector(MachineMenuActions.toggleCamera(_:)), keyEquivalent: "")
        camera.target = target
        camera.state = report?.settings.on == true ? .on : .off
        camera.setAccessibilityValue(camera.state == .on ? 1 : 0)
        camera.isEnabled = report != nil
        camera.setAccessibilityIdentifier("machine.camera.toggle")
        menu.addItem(camera)
        guard let report else { return }
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: String(localized: "Status", bundle: .module)))
        menu.addItem(line(CameraWords.line(report)))
    }

    // A line that says something and does nothing.
    private static func line(_ text: String) -> NSMenuItem {
        let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }
}
