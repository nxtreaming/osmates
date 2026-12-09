import AppKit
import OSMatesSeamlessWire

// Keys in an app window go to the worker's KeyRouter before AppKit's menus see them, as with the keyboard
// captured (ADR-0048), and each waits there until the worker says whether the menus take it. The host's own ⌘Q, ⌘H,
// ⌥⌘H, ⌘M, ⌘` and ⌘V go to its menus and reach the guest never (ADR-0249 point 11).
@MainActor
final class SeamlessKeys {
    // The window a key event is for, when it is one of the host's.
    var window: (NSEvent) -> UInt64? = { _ in nil }
    var send: (WireKey) -> Void = { _ in }

    private var monitor: Any?
    private var serial: UInt64 = 0
    private var held: [(serial: UInt64, event: NSEvent)] = []
    // The keys the menus took, whose release stays with them.
    private var kept: Set<UInt16> = []

    // The worker answers each key within a second; a host that holds more lost answers.
    static let mostHeld = 64
    // kVK_ANSI_Grave, the key ⌘` cycles windows with on most layouts.
    static let grave: UInt16 = 50

    func start() {
        guard monitor == nil else { return }
        let answer: (NSEvent) -> NSEvent? = { [weak self] event in self?.handle(event) ?? event }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged], handler: answer)
    }

    func stop() {
        monitor.map(NSEvent.removeMonitor)
        monitor = nil
        held = []
        kept = []
    }

    func handle(_ event: NSEvent) -> NSEvent? {
        guard let window = window(event) else { return event }
        let characters =
            [.keyDown, .keyUp].contains(event.type) ? event.characters(byApplyingModifiers: .command) : nil
        switch event.type {
        case .keyDown where Self.isTheMenus(characters: characters, keyCode: event.keyCode, flags: event.modifierFlags):
            kept.insert(event.keyCode)
            serial += 1
            send(key(event, .down, characters: characters, window: window, menusTook: true))
            return event
        case .keyUp where kept.remove(event.keyCode) != nil:
            return event
        case .keyDown:
            send(hold(event, .down, characters: characters, window: window))
        case .keyUp:
            send(hold(event, .up, characters: characters, window: window))
        case .flagsChanged:
            send(hold(event, .flags, characters: nil, window: window))
        default:
            return event
        }
        return nil
    }

    // The worker's answer to the key `serial`: the menus get it, or nothing more does.
    func steps(serial: UInt64, menus: Bool) {
        guard let index = held.firstIndex(where: { $0.serial == serial }) else { return }
        let event = held.remove(at: index).event
        if menus, event.type == .keyDown {
            _ = NSApp.mainMenu?.performKeyEquivalent(with: event)
        }
    }

    static func isTheMenus(characters: String?, keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        let letter = characters?.lowercased()
        let grave = keyCode == grave || letter == "`"
        switch flags.intersection([.command, .option, .control, .shift]) {
        case [.command]:
            return grave || ["q", "h", "m", "v"].contains(letter)
        case [.command, .option]:
            return letter == "h"
        case [.command, .shift]:
            return grave
        default:
            return false
        }
    }

    private func hold(_ event: NSEvent, _ kind: WireKey.Kind, characters: String?, window: UInt64) -> WireKey {
        serial += 1
        held.append((serial, event))
        if held.count > Self.mostHeld {
            held.removeFirst(held.count - Self.mostHeld)
        }
        return key(event, kind, characters: characters, window: window, menusTook: false)
    }

    private func key(_ event: NSEvent, _ kind: WireKey.Kind, characters: String?, window: UInt64, menusTook: Bool)
        -> WireKey
    {
        WireKey(
            serial: serial, kind: kind, keyCode: event.keyCode, modifiers: event.modifierFlags.rawValue,
            characters: characters.map { String($0.prefix(WireLimits.characters / 4)) },
            isRepeat: kind != .flags && event.isARepeat, window: window,
            keyboardType: Int(event.cgEvent?.getIntegerValueField(.keyboardEventKeyboardType) ?? 0),
            menusTook: menusTook)
    }
}
