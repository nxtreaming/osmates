import Foundation
import OSMatesDomain

// The person's pointer at the display's pixels, as the worker hands it to the display's input (ADR-0249 point 11).
public enum AppsOnlyPointer: Equatable, Sendable {
    case move(DisplayPoint)
    case press(MouseButton, DisplayPoint)
    case release(MouseButton, DisplayPoint)
    // `pixelsPerPoint`: the display's pixels a point of the app window shows.
    case scroll(deltaX: Double, deltaY: Double, isPrecise: Bool, begins: Bool, pixelsPerPoint: Double, at: DisplayPoint)
    case pinch(magnification: Double, begins: Bool, ends: Bool, at: DisplayPoint)
}

// A host's pointer goes through the desktop's layout, not the window's, so a drag past a window's edge stays where the
// person points; a press on a window another covers in the latest list waits up to 250 ms for the Mac's order to reach
// the guest. A host's keys go through a router of its own, as the machine window's do with the keyboard captured, and
// reach the guest only while its foreground is the key window's guest window, one it owns, or one of its process; else
// they wait for a focus up to a second and then go nowhere, with the system's beep (ADR-0249 points 9 and 11).
extension AppsOnlyState {
    public struct PointerEvent: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case move, down, up, drag, scroll, magnify
        }

        public var kind: Kind
        // AppKit's button number: 0 left, 1 right, 2 middle, 3 and 4 the side buttons.
        public var button: Int?
        public var location: MacPoint
        // A magnify's magnification is its `deltaX`.
        public var deltaX: Double
        public var deltaY: Double
        public var isPrecise: Bool
        public var begins: Bool
        public var ends: Bool
        public var window: UInt64

        public init(
            kind: Kind, button: Int? = nil, location: MacPoint, deltaX: Double = 0, deltaY: Double = 0,
            isPrecise: Bool = false, begins: Bool = false, ends: Bool = false, window: UInt64
        ) {
            self.kind = kind
            self.button = button
            self.location = location
            self.deltaX = deltaX
            self.deltaY = deltaY
            self.isPrecise = isPrecise
            self.begins = begins
            self.ends = ends
            self.window = window
        }
    }

    public mutating func pointer(_ host: Host, _ event: PointerEvent, at now: ContinuousClock.Instant) -> [Effect] {
        guard phase == .on, hosts.contains(host), let layout else { return [] }
        let point = layout.displayPoint(of: event.location)
        guard let input = Self.input(of: event, at: point, pixelsPerPoint: Double(layout.scale)) else { return [] }
        var effects: [Effect] = []
        switch input {
        case .press(let button, let point):
            pressed[button] = point
            effects.append(.personUsed)
        case .release(let button, _):
            pressed[button] = nil
        case .move, .scroll, .pinch:
            break
        }
        if var held = heldPointer {
            held.inputs.append(input)
            heldPointer = held
            return effects
        }
        if event.kind == .down, let list, SeamlessPolicy.covered(list, at: point, target: event.window) {
            heldPointer = (now, [input])
            return effects + [.readMacOrder]
        }
        return effects + [.pointer(input)]
    }

    static func input(of event: PointerEvent, at point: DisplayPoint, pixelsPerPoint: Double) -> AppsOnlyPointer? {
        switch event.kind {
        case .move, .drag:
            return .move(point)
        case .down:
            return button(event.button).map { .press($0, point) }
        case .up:
            return button(event.button).map { .release($0, point) }
        case .scroll:
            return .scroll(
                deltaX: event.deltaX, deltaY: event.deltaY, isPrecise: event.isPrecise, begins: event.begins,
                pixelsPerPoint: pixelsPerPoint, at: point)
        case .magnify:
            return .pinch(magnification: event.deltaX, begins: event.begins, ends: event.ends, at: point)
        }
    }

    static func button(_ number: Int?) -> MouseButton? {
        switch number {
        case 0: .left
        case 1: .right
        case 2: .middle
        case 3: .back
        case 4: .forward
        default: nil
        }
    }

    mutating func flushPointer() -> [Effect] {
        guard let held = heldPointer else { return [] }
        heldPointer = nil
        return held.inputs.map { .pointer($0) }
    }

    // MARK: - Keys

    // `serial` is the host's key, which it holds until the answer; a key its own menus took has none.
    public mutating func key(
        _ host: Host, _ event: KeyRouter<UInt64>.Event, serial: UInt64, window: UInt64, macModifiers: Set<Key>?,
        at now: ContinuousClock.Instant
    ) -> [Effect] {
        let tookByMenus = if case .menusTook = event { true } else { false }
        guard phase == .on, hosts.contains(host) else {
            return tookByMenus ? [] : [.keySteps(host, serial: serial, menus: false)]
        }
        var router = routers[host] ?? makeRouter()
        let outcome = router.route(event, serial, macModifiers: macModifiers)
        routers[host] = router
        var effects: [Effect] = []
        if !tookByMenus {
            let menus = outcome.steps.contains { step in
                if case .menus(let token) = step { token == serial } else { false }
            }
            effects.append(.keySteps(host, serial: serial, menus: menus))
        }
        if outcome.isTouch {
            effects.append(.personUsed)
        }
        let transitions = outcome.steps.compactMap { step -> KeyTransition? in
            if case .key(let transition, _) = step { transition } else { nil }
        }
        guard !transitions.isEmpty else { return effects }
        return effects + send(transitions, from: host, window: window, at: now)
    }

    private mutating func send(
        _ transitions: [KeyTransition], from host: Host, window: UInt64, at now: ContinuousClock.Instant
    ) -> [Effect] {
        if var held = heldKeys {
            held.transitions += transitions
            heldKeys = held
            return []
        }
        guard !keysReach(window) else { return [.keys(transitions)] }
        heldKeys = HeldKeys(host: host, window: window, since: now, transitions: transitions)
        guard focusAsked != window else { return [] }
        focusAsked = window
        return [.act(window, .focus)]
    }

    func keysReach(_ window: UInt64) -> Bool {
        guard var list else { return false }
        list.foreground = foreground
        return SeamlessPolicy.keysReach(list, keyWindow: window)
    }

    mutating func flushKeysIfTheyReach() -> [Effect] {
        guard let held = heldKeys, keysReach(held.window) else { return [] }
        heldKeys = nil
        return [.keys(held.transitions)]
    }

    // A paste presses the guest's paste keys, which reach the key window's guest window only once it has the focus: the
    // window to focus first, nil when keys reach it already or Windows keeps it from the helper.
    public var pasteFocus: UInt64? {
        guard phase == .on, let keyWindow, !keysReach(keyWindow), list?.window(keyWindow)?.elevated == false else {
            return nil
        }
        return keyWindow
    }

    // I/O > Keyboard Shortcuts changed: each router takes it at its next Command press.
    public mutating func styleChanged(_ style: ShortcutProfile?) {
        conditions?.style = style
        for host in routers.keys {
            routers[host]?.style = style
        }
    }

    func makeRouter() -> KeyRouter<UInt64> {
        var router = KeyRouter<UInt64>(style: conditions?.style, system: .windows, watchesReleaseChord: false)
        router.appsOnlyIsTheMacs = true
        return router
    }

    // What a host's router holds in the guest goes up, as when capture ends.
    mutating func letGoOfKeys(of host: Host) -> [Effect] {
        if heldKeys?.host == host {
            heldKeys = nil
        }
        if keyHost == host {
            keyHost = nil
        }
        guard var router = routers.removeValue(forKey: host) else { return [] }
        let held = router.captureEnded()
        return held.keys.isEmpty ? [] : [.keys(held.keys.map(KeyTransition.up))]
    }

    // Every key and button the person holds in the guest goes up as the view ends.
    mutating func letGoOfInput() -> [Effect] {
        var effects: [Effect] = []
        for host in routers.keys.sorted(by: { $0.description < $1.description }) {
            effects += letGoOfKeys(of: host)
        }
        heldKeys = nil
        heldPointer = nil
        for (button, point) in pressed.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            effects.append(.pointer(.release(button, point)))
        }
        pressed = [:]
        return effects
    }
}
