import Foundation
import OSMatesApplication
import OSMatesDomain
import os

// The guest agent's devices: without the framework's display, its view gives input to nothing (ADR-0175).
@MainActor
final class GuestInputDevices {
    enum Device {
        case keyboard, tablet
    }

    // libinput takes a press within 25 ms of a release for a bounce of the button, and drops it.
    static let buttonGap = Duration.milliseconds(30)
    // A wheel event's most notches, and the time between two, so that the guest's buffer of 64 events never fills.
    static let notchesAnEvent = 10.0
    static let wheelGap = Duration.milliseconds(10)

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "input")

    private let keyInterval: Duration
    private let handoverInterval: Duration
    private let dragStepInterval: Duration
    private var channel: (any GuestInputChannel)?
    // Every key down, modifiers among them, and the buttons in the order they went down.
    private(set) var keys: Set<Key> = []
    private(set) var buttons: [MouseButton] = []
    private(set) var pointer: DisplayPoint?
    private var device: Device?
    private var lastTurn: ContinuousClock.Instant?
    private var lastKeyChange: ContinuousClock.Instant?
    private var lastButton: ContinuousClock.Instant?
    // The parts of a high-resolution unit a scroll left, and the units short of a whole notch, which the guest's
    // REL_WHEEL counts as Linux's HID input does.
    private var wheelRest = (x: 0.0, y: 0.0)
    private var notchRest = (x: 0, y: 0)

    init(
        keyInterval: Duration = InputAction.keyInterval,
        handoverInterval: Duration = InputSynthesizer.handoverInterval,
        dragStepInterval: Duration = InputSynthesizer.dragStepInterval
    ) {
        self.keyInterval = keyInterval
        self.handoverInterval = handoverInterval
        self.dragStepInterval = dragStepInterval
    }

    var isConnected: Bool { channel != nil }

    // A new connection's devices hold nothing: the agent let go of everything the last one pressed.
    func attach(_ channel: any GuestInputChannel) {
        self.channel = channel
        keys = []
        buttons = []
        pointer = nil
        device = nil
        wheelRest = (0, 0)
        notchRest = (0, 0)
    }

    func detach(_ channel: any GuestInputChannel) {
        guard self.channel === channel else { return }
        self.channel = nil
    }

    // Display 0 alone, of `width` by `height`.
    func perform(_ actions: [InputAction], width: Int, height: Int, deadline: InputDeadline? = nil) async throws {
        try await perform(actions, map: TabletMap(width: width, height: height), deadline: deadline)
    }

    // Every point and paste is checked first, so that a refused action leaves none of the others' keys down. Each
    // display's point lands on the tablet through the desktop's layout, as on the engine's USB tablet (ADR-0226).
    func perform(_ actions: [InputAction], map: TabletMap, deadline: InputDeadline? = nil) async throws {
        guard channel != nil else {
            throw VirtualizationError.inputFailed(
                "the guest agent has not opened the machine's keyboard and tablet yet")
        }
        for action in actions {
            for point in action.points {
                try map.check(point)
            }
            if case .paste = action {
                throw VirtualizationError.inputFailed("pasting goes through the guest agent")
            }
        }
        for action in actions {
            try await perform(action, map, deadline)
        }
    }

    private func perform(_ action: InputAction, _ map: TabletMap, _ deadline: InputDeadline?) async throws {
        switch action {
        case .press(let keystroke):
            try await holding(Self.keys(keystroke.modifiers), deadline) {
                try await press(keystroke.key, deadline)
            }
        case .keyDown(let key):
            try await down(key, deadline)
        case .keyUp(let key):
            try await up(key)
        case .type(let text):
            try await type(try USKeyboardLayout.runs(typing: text), deadline)
        case .keystrokes(let runs):
            try await type(runs, deadline)
        case .paste:
            break
        case .move(let point):
            try await handOver(to: .tablet)
            try admit(deadline) { move(to: point, map) }
        case .click(let point, let button, let count, let modifiers):
            try await holding(Self.keys(modifiers), deadline) {
                try await handOver(to: .tablet)
                try admit(deadline) { move(to: point, map) }
                for _ in 0..<count {
                    try await self.button(button, isDown: true, at: point, map, deadline)
                    try await self.button(button, isDown: false, at: point, map, nil)
                }
            }
        case .buttonDown(let button, let point):
            try await self.button(button, isDown: true, at: point, map, deadline)
        case .buttonUp(let button, let point):
            try await self.button(button, isDown: false, at: point, map, nil)
        case .drag(let path, let button, let modifiers):
            try await holding(Self.keys(modifiers), deadline) {
                try await drag(path, button, map, deadline)
            }
        case .scroll(let point, let deltaX, let deltaY, let modifiers):
            try await holding(Self.keys(modifiers), deadline) {
                try await handOver(to: .tablet)
                try admit(deadline) { move(to: point, map) }
                try await scroll(deltaX: deltaX, deltaY: deltaY, deadline)
            }
        }
    }

    // MARK: - Keyboard

    // A combination's modifiers are their left-hand keys.
    private static func keys(_ modifiers: Set<KeyModifier>) -> [Key] {
        KeyModifier.allCases.filter(modifiers.contains).map(\.key)
    }

    private func press(_ key: Key, _ deadline: InputDeadline?) async throws {
        try await down(key, deadline)
        try await up(key)
    }

    // Each run's modifier keys held around its keys (ADR-0115).
    private func type(_ runs: [KeystrokeRun], _ deadline: InputDeadline?) async throws {
        for run in runs {
            try await holding(run.modifiers, deadline) {
                for key in run.keys {
                    try await press(key, deadline)
                }
            }
        }
    }

    // Modifier keys go down in the order given and up in reverse; those already down stay down. A cancelled task
    // leaves what is down for its canceller to let up; another error lets the keys this pressed up first.
    private func holding(_ modifiers: [Key], _ deadline: InputDeadline?, _ body: () async throws -> Void) async throws {
        let added = modifiers.filter { !keys.contains($0) }
        var pressed: [Key] = []
        do {
            for key in added {
                try await down(key, deadline)
                pressed.append(key)
            }
            try await body()
        } catch {
            if !(error is CancellationError) {
                for key in pressed.reversed() {
                    try? await up(key)
                }
            }
            throw error
        }
        for key in added.reversed() {
            try await up(key)
        }
    }

    private func down(_ key: Key, _ deadline: InputDeadline?) async throws {
        try await keyboardTurn()
        try admit(deadline) {
            keys.insert(key)
            send([.key(LinuxKeyCodes.code(of: key), isDown: true), .report])
        }
        lastKeyChange = .now
    }

    // A key up always goes, so that nothing stays down.
    private func up(_ key: Key) async throws {
        try await keyboardTurn()
        keys.remove(key)
        send([.key(LinuxKeyCodes.code(of: key), isDown: false), .report])
        lastKeyChange = .now
    }

    // One change a key interval, and never two within a millisecond, so a late turn does not crowd the next
    // (ADR-0066).
    private func keyboardTurn() async throws {
        try await handOver(to: .keyboard)
        let now = ContinuousClock.now
        let turn = lastTurn.map { max($0 + keyInterval, now) } ?? now
        lastTurn = turn
        while true {
            let wakes = lastKeyChange.map { max(turn, $0 + InputState.leastGap) } ?? turn
            guard wakes > .now else { break }
            try await Task.sleep(until: wakes, tolerance: .microseconds(500), clock: .continuous)
        }
    }

    // The keyboard and the tablet are two devices in the guest, whose events a compositor may read in either order,
    // so a shift-click could arrive as the click, then shift. A cancelled task stops here, with the device it had.
    private func handOver(to device: Device) async throws {
        guard let last = self.device, last != device else {
            self.device = device
            return
        }
        try await Task.sleep(for: handoverInterval)
        self.device = device
    }

    // MARK: - Tablet

    private func move(to point: DisplayPoint, _ map: TabletMap) {
        pointer = point
        send(Self.place(point, map) + [.report])
    }

    private static func place(_ point: DisplayPoint, _ map: TabletMap) -> [LinuxInputEvent] {
        let place = map.tablet(point)
        return [.absolute(LinuxInputDevices.x, Int32(place.x)), .absolute(LinuxInputDevices.y, Int32(place.y))]
    }

    // A release always goes, where the action says; a press only inside the view's gate.
    private func button(
        _ button: MouseButton, isDown: Bool, at point: DisplayPoint, _ map: TabletMap, _ deadline: InputDeadline?
    ) async throws {
        try await handOver(to: .tablet)
        if let lastButton {
            let wakes = lastButton + Self.buttonGap
            if wakes > .now {
                try await Task.sleep(until: wakes, clock: .continuous)
            }
        }
        let change = {
            if isDown {
                if !self.buttons.contains(button) { self.buttons.append(button) }
            } else {
                self.buttons.removeAll { $0 == button }
            }
            self.pointer = point
            self.send(Self.place(point, map) + [.key(LinuxInputDevices.code(of: button), isDown: isDown), .report])
        }
        if isDown {
            try admit(deadline, change)
            Self.logger.debug("button down \(point.x, privacy: .public),\(point.y, privacy: .public)")
        } else {
            change()
        }
        lastButton = .now
    }

    // On the tablet, so that a drag from one display to another crosses the desktop between them. A cancelled drag
    // leaves its button down for the canceller's release (ADR-0085).
    private func drag(_ path: [DisplayPoint], _ button: MouseButton, _ map: TabletMap, _ deadline: InputDeadline?)
        async throws
    {
        try await handOver(to: .tablet)
        try admit(deadline) { move(to: path[0], map) }
        try await self.button(button, isDown: true, at: path[0], map, deadline)
        do {
            for (start, end) in zip(path, path.dropFirst()) {
                let (from, to) = (map.tablet(start), map.tablet(end))
                for step in 1...InputSynthesizer.dragSteps {
                    try await Task.sleep(for: dragStepInterval)
                    let fraction = Double(step) / Double(InputSynthesizer.dragSteps)
                    let place = (
                        x: Int32((Double(from.x) + (Double(to.x) - Double(from.x)) * fraction).rounded()),
                        y: Int32((Double(from.y) + (Double(to.y) - Double(from.y)) * fraction).rounded())
                    )
                    try admit(deadline) {
                        pointer = step == InputSynthesizer.dragSteps ? end : start
                        send([
                            .absolute(LinuxInputDevices.x, place.x), .absolute(LinuxInputDevices.y, place.y), .report,
                        ])
                    }
                }
            }
        } catch {
            if !(error is CancellationError) {
                try? await self.button(button, isDown: false, at: pointer ?? path[0], map, nil)
            }
            throw error
        }
        try await self.button(button, isDown: false, at: path[path.count - 1], map, nil)
    }

    // Notches as REL_WHEEL_HI_RES, 120 a notch, and REL_WHEEL each time those make a whole notch; a positive notch
    // scrolls down and right, a positive REL_WHEEL up.
    private func scroll(deltaX: Double, deltaY: Double, _ deadline: InputDeadline?) async throws {
        let parts = Int(max(1, (max(abs(deltaX), abs(deltaY)) / Self.notchesAnEvent).rounded(.up)))
        for index in 0..<parts {
            if index > 0 {
                try await Task.sleep(for: Self.wheelGap)
            }
            let events = wheel(deltaX: deltaX / Double(parts), deltaY: deltaY / Double(parts))
            guard !events.isEmpty else { continue }
            try admit(deadline) { send(events + [.report]) }
        }
    }

    func wheel(deltaX: Double, deltaY: Double) -> [LinuxInputEvent] {
        var events: [LinuxInputEvent] = []
        let units = Double(LinuxInputDevices.unitsPerNotch)
        let vertical = Self.whole(&wheelRest.y, adding: -deltaY * units)
        let horizontal = Self.whole(&wheelRest.x, adding: deltaX * units)
        if vertical != 0 {
            let notches = Self.notches(&notchRest.y, adding: vertical)
            if notches != 0 { events.append(.relative(LinuxInputDevices.wheel, notches)) }
            events.append(.relative(LinuxInputDevices.wheelHighResolution, vertical))
        }
        if horizontal != 0 {
            let notches = Self.notches(&notchRest.x, adding: horizontal)
            if notches != 0 { events.append(.relative(LinuxInputDevices.horizontalWheel, notches)) }
            events.append(.relative(LinuxInputDevices.horizontalWheelHighResolution, horizontal))
        }
        return events
    }

    // The whole units of what the axis carries, the rest kept; a turn the other way drops the rest.
    private static func whole(_ rest: inout Double, adding units: Double) -> Int32 {
        if rest != 0, (rest < 0) != (units < 0) { rest = 0 }
        let total = rest + units
        let nearest = total.rounded()
        let whole = abs(total - nearest) < 1e-9 ? nearest : total.rounded(.towardZero)
        rest = total - whole
        return Int32(whole)
    }

    private static func notches(_ rest: inout Int, adding units: Int32) -> Int32 {
        if rest != 0, (rest < 0) != (units < 0) { rest = 0 }
        let total = rest + Int(units)
        let notches = total / LinuxInputDevices.unitsPerNotch
        rest = total - notches * LinuxInputDevices.unitsPerNotch
        return Int32(notches)
    }

    // MARK: - Releasing

    // Every key callers' actions hold goes up, keys before modifiers, then after the handover the buttons where the
    // pointer is (ADR-0085).
    func releaseHeld() async {
        let held = keys.sorted { ($0.modifier != nil ? 1 : 0, $0.rawValue) < ($1.modifier != nil ? 1 : 0, $1.rawValue) }
        for key in held {
            try? await up(key)
        }
        let pressed = buttons
        guard !pressed.isEmpty else { return }
        try? await handOver(to: .tablet)
        buttons = []
        send(pressed.map { .key(LinuxInputDevices.code(of: $0), isDown: false) } + [.report])
    }

    // MARK: - Sending

    // A view's hand-off runs inside its gate, which refuses it once the view ended or its 10 seconds passed.
    private func admit(_ deadline: InputDeadline?, _ handOff: () throws -> Void) throws {
        guard let deadline else { return try handOff() }
        guard try deadline.admit(handOff) == .delivered else { throw InputError.inputExpired }
    }

    // A connection that closed meanwhile takes nothing; the next one starts with nothing down.
    private func send(_ events: [LinuxInputEvent]) {
        do {
            try channel?.send(events)
        } catch {
            Self.logger.notice("The guest agent's input connection closed under input: \(error, privacy: .public)")
        }
    }
}
