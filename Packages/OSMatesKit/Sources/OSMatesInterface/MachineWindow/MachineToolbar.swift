import AppKit
import OSMatesPresentation

// The machine window's toolbar: the engine's actions for the window, then Send Keys and the worker's Clipboard and Sound
// menus. Icon only, with labels for customization and VoiceOver; each item is a menu command too, as the Human
// Interface Guidelines ask, and its configuration is saved per guest system (ADR-0048).
@MainActor
public final class MachineToolbar: NSObject, NSToolbarDelegate {
    public static let primary = NSToolbarItem.Identifier("com.osmates.OSMates.machine.primary")
    public static let shutDown = NSToolbarItem.Identifier("com.osmates.OSMates.machine.shutDown")
    public static let forceStop = NSToolbarItem.Identifier("com.osmates.OSMates.machine.forceStop")
    public static let snapshot = NSToolbarItem.Identifier("com.osmates.OSMates.machine.snapshot")
    public static let restart = NSToolbarItem.Identifier("com.osmates.OSMates.machine.restart")
    public static let keys = NSToolbarItem.Identifier("com.osmates.OSMates.machine.keys")
    public static let capture = NSToolbarItem.Identifier("com.osmates.OSMates.machine.capture")
    public static let allDisplays = NSToolbarItem.Identifier("com.osmates.OSMates.machine.allDisplays")
    public static let appsOnly = NSToolbarItem.Identifier("com.osmates.OSMates.machine.appsOnly")

    // Start, Pause or Resume, Shut Down and Take Snapshot show by default; the rest of the placement is in the palette.
    private static let shownByDefault: Set<ActionPlacement.Choice> = [
        .primary, .action(.shutDown), .action(.takeSnapshot),
    ]

    public weak var target: AnyObject?
    // The items of `trailing`, which the worker makes with their menus.
    public var makeItem: (NSToolbarItem.Identifier) -> NSToolbarItem? = { _ in nil }
    private let trailing: [NSToolbarItem.Identifier]
    private let keysMenu: () -> NSMenu
    // Full Screen on All Displays, in the palette of a machine that shows more than one display (ADR-0226).
    private let offersAllDisplays: Bool
    // Apps Only, in the palette of a Windows machine on the engine (ADR-0249 point 2).
    private let offersAppsOnly: Bool
    private var primaryItem: NSToolbarItem?
    private var captureItem: NSToolbarItem?
    private var primary: MachineAction = .pause
    private var captureHelp = MachineWindowWords.captureHelp(releasesWithChord: true, staysWithMac: .nothing)

    public init(
        trailing: [NSToolbarItem.Identifier], offersAllDisplays: Bool = false, offersAppsOnly: Bool = false,
        keysMenu: @escaping () -> NSMenu
    ) {
        self.trailing = trailing
        self.offersAllDisplays = offersAllDisplays
        self.offersAppsOnly = offersAppsOnly
        self.keysMenu = keysMenu
    }

    private static var actions: [(identifier: NSToolbarItem.Identifier, choice: ActionPlacement.Choice)] {
        ActionPlacement.machineWindowToolbar.groups.joined().compactMap { slot in
            identifier(of: slot.choice).map { ($0, slot.choice) }
        }
    }

    private static func identifier(of choice: ActionPlacement.Choice) -> NSToolbarItem.Identifier? {
        switch choice {
        case .primary: primary
        case .action(.shutDown): shutDown
        case .action(.takeSnapshot): snapshot
        case .action(.forceStop): forceStop
        case .action(.restart): restart
        default: nil
        }
    }

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Self.actions.filter { Self.shownByDefault.contains($0.choice) }.map(\.identifier) + [.flexibleSpace, Self.keys]
            + trailing
    }

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Self.actions.map(\.identifier) + [Self.capture, Self.keys] + (offersAllDisplays ? [Self.allDisplays] : [])
            + (offersAppsOnly ? [Self.appsOnly] : []) + trailing + [.flexibleSpace, .space]
    }

    public func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch itemIdentifier {
        case Self.primary:
            let item = button(itemIdentifier, action: #selector(MachineWindowActions.primaryAction(_:)))
            primaryItem = item
            show(primary, on: item)
            return item
        case Self.shutDown:
            return button(
                itemIdentifier, .shutDown, symbol: "power", action: #selector(MachineWindowActions.shutDownMachine(_:)))
        case Self.snapshot:
            return button(
                itemIdentifier, .takeSnapshot, symbol: "camera",
                action: #selector(MachineWindowActions.takeSnapshot(_:)))
        case Self.forceStop:
            return button(
                itemIdentifier, .forceStop, symbol: "stop.circle",
                action: #selector(MachineWindowActions.forceStopMachine(_:)))
        case Self.restart:
            return button(
                itemIdentifier, .restart, symbol: "arrow.clockwise",
                action: #selector(MachineWindowActions.restartMachine(_:)))
        case Self.capture:
            let item = button(itemIdentifier, action: #selector(MachineWindowActions.toggleKeyboardCapture(_:)))
            let label = String(localized: "Capture Keyboard", bundle: .module)
            item.label = label
            item.paletteLabel = label
            item.image = NSImage(systemSymbolName: "command", accessibilityDescription: label)
            item.toolTip = captureHelp
            captureItem = item
            return item
        case Self.allDisplays:
            let item = button(
                itemIdentifier, action: #selector(MachineWindowActions.toggleFullScreenOnAllDisplays(_:)))
            item.label = MachineWindowWords.allDisplaysLabel
            item.paletteLabel = MachineWindowWords.enterFullScreenOnAllDisplays
            item.toolTip = MachineWindowWords.enterFullScreenOnAllDisplaysHelp
            item.image = NSImage(systemSymbolName: "display.2", accessibilityDescription: item.paletteLabel)
            return item
        case Self.appsOnly:
            let item = button(itemIdentifier, action: #selector(MachineWindowActions.toggleAppsOnly(_:)))
            item.label = MachineWindowWords.appsOnlyLabel
            item.paletteLabel = MachineWindowWords.appsOnlyLabel
            item.toolTip = MachineWindowWords.showAppsOnlyHelp
            item.image = NSImage(systemSymbolName: "macwindow.on.rectangle", accessibilityDescription: item.label)
            return item
        case Self.keys:
            let item = NSMenuToolbarItem(itemIdentifier: itemIdentifier)
            item.label = SendKeysWords.toolbarLabel
            item.paletteLabel = SendKeysWords.menu
            item.toolTip = SendKeysWords.toolbarHelp
            item.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: item.paletteLabel)
            item.showsIndicator = true
            item.menu = keysMenu()
            return item
        default:
            return makeItem(itemIdentifier)
        }
    }

    private func button(
        _ identifier: NSToolbarItem.Identifier, _ action: MachineAction? = nil, symbol: String? = nil,
        action selector: Selector
    ) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.target = target
        item.action = selector
        item.isBordered = true
        if let action, let symbol {
            show(action, symbol: symbol, on: item)
        }
        return item
    }

    private func show(_ action: MachineAction, symbol: String, on item: NSToolbarItem) {
        item.label = action.toolbarLabel
        item.paletteLabel = action.toolbarLabel
        item.toolTip = action.help
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: action.toolbarLabel)
    }

    // Start, Pause and Resume share one item, whose title, symbol and help follow the machine.
    private func show(_ primary: MachineAction, on item: NSToolbarItem) {
        show(primary, symbol: primary == .pause ? "pause.fill" : "play.fill", on: item)
    }

    // A suspended machine's item says Resume, though it dispatches as a Start (ADR-0064).
    public func update(commands: MachineCommands) {
        let action = commands.actions.resolve(.primary)
        guard action != primary else { return }
        primary = action
        if let primaryItem {
            show(action, on: primaryItem)
        }
    }

    public func update(captureHelp help: String) {
        captureHelp = help
        captureItem?.toolTip = help
    }
}
