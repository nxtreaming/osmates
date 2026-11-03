import AppKit
import OSMatesPresentation

// Each item is a Machine menu command too, as the Human Interface Guidelines ask (ADR-0048).
@MainActor
final class MachineToolbar: NSObject, NSToolbarDelegate {
    static let primary = NSToolbarItem.Identifier("com.osmates.OSMates.machine.primary")
    static let shutDown = NSToolbarItem.Identifier("com.osmates.OSMates.machine.shutDown")
    static let forceStop = NSToolbarItem.Identifier("com.osmates.OSMates.machine.forceStop")
    static let snapshot = NSToolbarItem.Identifier("com.osmates.OSMates.machine.snapshot")
    static let keys = NSToolbarItem.Identifier("com.osmates.OSMates.machine.keys")
    static let capture = NSToolbarItem.Identifier("com.osmates.OSMates.machine.capture")

    weak var controller: MachineWindowController?
    private let traits: MachineTraits
    private var primaryItem: NSToolbarItem?
    private(set) var clipboardItem: ClipboardToolbarItem?
    private(set) var soundItem: SoundToolbarItem?
    private var shown: MachineCommands.Primary?

    init(traits: MachineTraits) {
        self.traits = traits
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.primary, Self.shutDown, Self.snapshot, .flexibleSpace, Self.keys]
            + (traits.hasClipboard ? [ClipboardToolbarItem.identifier] : [])
            + (traits.hasSound ? [SoundToolbarItem.identifier] : [])
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [Self.forceStop, Self.capture, .space]
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard let controller else { return nil }
        switch itemIdentifier {
        case Self.primary:
            let item = button(
                itemIdentifier, label: MachineText.primary(.pause), symbol: "pause.fill",
                action: #selector(MachineWindowController.primaryAction(_:)),
                toolTip: String(localized: "Start, pause or resume the machine"))
            primaryItem = item
            shown = nil
            update(commands: controller.model.commands)
            return item
        case Self.shutDown:
            return button(
                itemIdentifier, label: String(localized: "Shut Down"), symbol: "power",
                action: #selector(MachineWindowController.shutDownMachine(_:)),
                toolTip: String(localized: "Ask the guest to shut down"))
        case Self.forceStop:
            return button(
                itemIdentifier, label: String(localized: "Force Stop"), symbol: "stop.circle",
                action: #selector(MachineWindowController.forceStopMachine(_:)),
                toolTip: String(localized: "Stop the machine at once"))
        case Self.snapshot:
            return button(
                itemIdentifier, label: String(localized: "Take Snapshot"), symbol: "camera",
                action: #selector(MachineWindowController.takeSnapshot(_:)),
                toolTip: String(localized: "Save the machine as it is now"))
        case Self.capture:
            return button(
                itemIdentifier, label: String(localized: "Keyboard"), symbol: "command",
                action: #selector(MachineWindowController.toggleKeyboardCapture(_:)),
                toolTip: String(localized: "Capture or release the keyboard"))
        case Self.keys:
            let item = NSMenuToolbarItem(itemIdentifier: itemIdentifier)
            item.label = String(localized: "Keys")
            item.paletteLabel = String(localized: "Send Keys")
            item.toolTip = String(localized: "Send keys the Mac keeps for itself or lacks")
            item.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: String(localized: "Keys"))
            item.showsIndicator = true
            item.menu = MainMenu.sendKeysMenu(traits: traits, withStyles: true)
            return item
        case ClipboardToolbarItem.identifier:
            let item = ClipboardToolbarItem { [weak controller] sharing in controller?.choose(sharing) }
            if let status = controller.model.report.clipboard {
                item.show(status)
            }
            clipboardItem = item
            return item
        case SoundToolbarItem.identifier:
            let item = SoundToolbarItem(
                mute: { [weak controller] muted in controller?.setMuted(muted) },
                microphone: { [weak controller] on in controller?.setMicrophone(on) })
            item.show(controller.model.report.sound, changes: controller.model.traits.changesSound)
            soundItem = item
            return item
        default:
            return nil
        }
    }

    private func button(
        _ identifier: NSToolbarItem.Identifier, label: String, symbol: String, action: Selector, toolTip: String
    ) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = label
        item.paletteLabel = label
        item.toolTip = toolTip
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.target = controller
        item.action = action
        item.isBordered = true
        return item
    }

    // Start, Pause and Resume share one item, whose title and symbol follow the machine.
    func update(commands: MachineCommands) {
        guard let primaryItem, shown != commands.primary else { return }
        shown = commands.primary
        let label = MachineText.primary(commands.primary)
        primaryItem.label = label
        primaryItem.image = NSImage(
            systemSymbolName: MachineText.primarySymbol(commands.primary), accessibilityDescription: label)
    }
}
