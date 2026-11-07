import AppKit
import OSMatesDomain
import OSMatesInterface

// A machine's mute and microphone, with the same menu as I/O > Sound (ADR-0099, ADR-0144).
final class SoundToolbarItem: NSMenuToolbarItem {
    static let identifier = NSToolbarItem.Identifier("com.osmates.OSMates.sound")

    private weak var menuTarget: AnyObject?

    init(target: AnyObject) {
        menuTarget = target
        super.init(itemIdentifier: Self.identifier)
        label = String(localized: "Sound")
        paletteLabel = String(localized: "Sound")
        toolTip = String(localized: "Whether the Mac plays this machine’s sound, and whether it hears your microphone")
        show(nil, changes: false)
    }

    // `changes` is false where osmatesd takes no change of the machine's sound, which then only shows it.
    func show(_ report: SoundReport?, changes: Bool) {
        let muted = report?.settings.muted ?? true
        image = NSImage(
            systemSymbolName: muted ? "speaker.slash" : "speaker.wave.2",
            accessibilityDescription: muted ? String(localized: "Muted") : String(localized: "Sound"))
        let menu = NSMenu(title: String(localized: "Sound"))
        menu.autoenablesItems = false
        MachineMenus.fillSound(menu, report: report, changes: changes, target: menuTarget)
        self.menu = menu
    }
}
