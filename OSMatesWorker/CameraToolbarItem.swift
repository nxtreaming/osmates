import AppKit
import OSMatesDomain
import OSMatesInterface

// The machine's camera, with the same menu as I/O > Camera: its symbol is filled while the Mac's camera reaches the
// guest, which the Mac's camera light shows too (ADR-0198).
final class CameraToolbarItem: NSMenuToolbarItem {
    static let identifier = NSToolbarItem.Identifier("com.osmates.OSMates.camera")

    private weak var menuTarget: AnyObject?

    init(target: AnyObject) {
        menuTarget = target
        super.init(itemIdentifier: Self.identifier)
        label = String(localized: "Camera")
        paletteLabel = String(localized: "Camera")
        toolTip = String(localized: "Whether this machine has a camera, and whether it sees the Mac’s camera now")
        show(nil)
    }

    func show(_ report: CameraReport?) {
        let state = report?.settings.on == true ? report?.state : nil
        let symbol = NSImage(
            systemSymbolName: CameraWords.symbol(state),
            accessibilityDescription: report.map { CameraWords.line($0) } ?? String(localized: "Camera"))
        // Green while live, as macOS shows a camera in use.
        image =
            state == .live
            ? symbol?.withSymbolConfiguration(NSImage.SymbolConfiguration(hierarchicalColor: .systemGreen)) : symbol
        let menu = NSMenu(title: String(localized: "Camera"))
        menu.autoenablesItems = false
        MachineMenus.fillCamera(menu, report: report, target: menuTarget)
        self.menu = menu
    }
}
