import AppKit
import OSMatesDomain

// A machine's mute and microphone, in the toolbar and in Machine > Sound (ADR-0099, ADR-0144).
final class SoundToolbarItem: NSMenuToolbarItem {
    static let identifier = NSToolbarItem.Identifier("com.osmates.OSMates.sound")
    static let menuIdentifier = NSUserInterfaceItemIdentifier("com.osmates.OSMates.sound")

    private let mute: (Bool) -> Void
    private let microphone: (Bool) -> Void
    private var shown: SoundReport?

    init(mute: @escaping (Bool) -> Void, microphone: @escaping (Bool) -> Void) {
        self.mute = mute
        self.microphone = microphone
        super.init(itemIdentifier: Self.identifier)
        label = String(localized: "Sound")
        paletteLabel = String(localized: "Sound")
        toolTip = String(localized: "Whether the Mac plays this machine’s sound, and whether it hears your microphone")
        show(nil, changes: false)
    }

    // `changes` is false where osmatesd takes no change of the machine's sound, which then only shows it.
    func show(_ report: SoundReport?, changes: Bool) {
        shown = report
        let muted = report?.settings.muted ?? true
        image = NSImage(
            systemSymbolName: muted ? "speaker.slash" : "speaker.wave.2",
            accessibilityDescription: muted ? String(localized: "Muted") : String(localized: "Sound"))
        menu = Self.menu(
            for: report, changes: changes, target: self, mute: #selector(toggleMute(_:)),
            microphone: #selector(toggleMicrophone(_:)))
    }

    // Mute and Microphone, then what the Mac does with each, as lines that do nothing.
    static func menu(
        for report: SoundReport?, changes: Bool, target: AnyObject, mute: Selector, microphone: Selector
    ) -> NSMenu {
        let menu = NSMenu(title: String(localized: "Sound"))
        // Autoenabling would ignore isEnabled and enable the status lines, which have no action.
        menu.autoenablesItems = false
        let muteItem = NSMenuItem(title: String(localized: "Mute"), action: mute, keyEquivalent: "")
        muteItem.target = target
        muteItem.state = report?.settings.muted ?? true ? .on : .off
        // XCUITest reads no menu item's checkmark.
        muteItem.setAccessibilityValue(muteItem.state == .on ? 1 : 0)
        muteItem.isEnabled = report != nil && changes
        muteItem.setAccessibilityIdentifier("machine.sound.mute")
        menu.addItem(muteItem)
        let microphoneItem = NSMenuItem(title: String(localized: "Microphone"), action: microphone, keyEquivalent: "")
        microphoneItem.target = target
        microphoneItem.state = report?.settings.microphone == true ? .on : .off
        microphoneItem.isEnabled = report != nil && changes
        microphoneItem.setAccessibilityIdentifier("machine.sound.microphone")
        menu.addItem(microphoneItem)
        guard let report else { return menu }
        menu.addItem(.separator())
        for line in MachineText.soundLines(report) {
            let item = NSMenuItem(title: line, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        return menu
    }

    @objc private func toggleMute(_ sender: NSMenuItem) {
        mute(!(shown?.settings.muted ?? true))
    }

    @objc private func toggleMicrophone(_ sender: NSMenuItem) {
        microphone(!(shown?.settings.microphone ?? false))
    }
}
