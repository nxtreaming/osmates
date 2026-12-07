import AppKit
import IOKit.hidsystem
import OSMatesApplication
import OSMatesDomain
import Virtualization
import os

// The worker's phases of an agent's input (ADR-0074 point 16).
let inputPathSignposter = OSSignposter(subsystem: "com.osmates.OSMates", category: "input-path")

// Turns input actions into the AppKit events that `VZVirtualMachineView` turns into the reports of the guest's
// keyboard and pointing device (ADR-0011).
//
// The events are what the view receives from real hardware: modifier changes carry the device-dependent flag of
// the key, as hardware events do, and mouse events carry their button number. A scroll goes as wheel events of
// the window at the action's point, in the lines of the guest's pointing device (ADR-0067). Keys and buttons that go
// down stay down in `InputState` until they come up. Every event carries the modifiers the person holds too, so that
// neither lets go of the other's (ADR-0054).
@MainActor
struct InputSynthesizer {
    // Pointer positions between two points of a drag, so that the guest sees the pointer move while the button is
    // down.
    static let dragSteps = 8
    static let dragStepInterval = Duration.milliseconds(10)
    // The pause when input moves between the keyboard and the pointing device; see `handOver(to:)`.
    static let handoverInterval = Duration.milliseconds(50)
    // The order of a takeover's lines: the window's pointer arriving, then the press (ADR-0085).
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "input")

    let view: NSView
    let display: DisplaySpec
    let state: InputState
    let keyboard: FrameworkKeyboard
    let pointer: FrameworkPointer
    // A view's input: each press, move, scroll and character goes only through its gate (ADR-0174 point 12).
    var deadline: InputDeadline? = nil

    // Every key and button is checked first, so that one the machine lacks leaves none of the others down.
    func perform(_ actions: [InputAction]) async throws {
        let interval = inputPathSignposter.beginInterval(
            "synthesize", id: inputPathSignposter.makeSignpostID(), "\(actions.caseNames, privacy: .public)")
        defer { inputPathSignposter.endInterval("synthesize", interval) }
        for action in actions {
            for key in action.keys {
                _ = try keyCode(key)
            }
            if let button = action.button, Self.buttonNumber(button) == nil {
                throw InputError.unsupportedButton(button)
            }
        }
        for action in actions {
            try await perform(action)
        }
    }

    private func perform(_ action: InputAction) async throws {
        guard let window = view.window else { throw VirtualizationError.displayUnavailable }
        switch action {
        case .press(let keystroke):
            try await handOver(to: .keyboard)
            try await press([keystroke.key], holding: Self.keys(keystroke.modifiers), in: window)
        case .keyDown(let key):
            try await handOver(to: .keyboard)
            try await down(key, in: window)
        case .keyUp(let key):
            try await handOver(to: .keyboard)
            try await up(key, in: window)
        case .type(let text):
            let runs = try USKeyboardLayout.runs(typing: text)
            try await handOver(to: .keyboard)
            for run in runs {
                try await press(run.keys, holding: run.modifiers, in: window)
            }
        case .keystrokes(let runs):
            try await handOver(to: .keyboard)
            for run in runs {
                try await press(run.keys, holding: run.modifiers, in: window)
            }
        case .paste:
            throw VirtualizationError.inputFailed("pasting goes through the guest agent")
        case .move(let point):
            try await handOver(to: .pointer)
            try admit { move(to: point, in: window) }
        case .click(let point, let button, let count, let modifiers):
            try await holding(Self.keys(modifiers), in: window) {
                move(to: point, in: window)
                for click in 1...count {
                    send(mouse: Self.downType(button), button: button, at: point, clickCount: click, in: window)
                    send(mouse: Self.upType(button), button: button, at: point, clickCount: click, in: window)
                }
            }
        case .buttonDown(let button, let point):
            try await handOver(to: .pointer)
            try admit {
                move(to: point, in: window)
                state.buttons.append(button)
                send(mouse: Self.downType(button), button: button, at: point, in: window)
            }
        case .buttonUp(let button, let point):
            try await handOver(to: .pointer)
            move(to: point, in: window)
            state.buttons.removeAll { $0 == button }
            send(mouse: Self.upType(button), button: button, at: point, in: window)
        case .drag(let path, let button, let modifiers):
            try await holding(Self.keys(modifiers), in: window) {
                move(to: path[0], in: window)
                state.buttons.append(button)
                send(mouse: Self.downType(button), button: button, at: path[0], in: window)
                do {
                    for (start, end) in zip(path, path.dropFirst()) {
                        for step in 1...Self.dragSteps {
                            try await Task.sleep(for: Self.dragStepInterval)
                            let fraction = Double(step) / Double(Self.dragSteps)
                            move(
                                to: DisplayPoint(
                                    x: start.x + Int((Double(end.x - start.x) * fraction).rounded()),
                                    y: start.y + Int((Double(end.y - start.y) * fraction).rounded())),
                                in: window)
                        }
                    }
                } catch {
                    // A cancelled drag leaves its button down for the canceller's release (ADR-0085).
                    if !(error is CancellationError) {
                        state.buttons.removeAll { $0 == button }
                        send(mouse: Self.upType(button), button: button, at: state.pointer ?? path[0], in: window)
                    }
                    throw error
                }
                state.buttons.removeAll { $0 == button }
                send(mouse: Self.upType(button), button: button, at: state.pointer ?? path[0], in: window)
            }
        case .scroll(let point, let deltaX, let deltaY, let modifiers):
            let wheels = pointer.wheels(deltaX: deltaX, deltaY: deltaY)
            try await holding(Self.keys(modifiers), in: window) {
                try admit { move(to: point, in: window) }
                for (index, wheel) in wheels.enumerated() {
                    // Apart, as a drag's moves are, so that the guest gets each wheel in a report of its own.
                    if index > 0 { try await Task.sleep(for: Self.dragStepInterval) }
                    try admit { try send(wheel: wheel, at: point, in: window) }
                }
            }
        }
    }

    // MARK: - Keyboard

    // A combination's modifiers are their left-hand keys.
    private static func keys(_ modifiers: Set<KeyModifier>) -> [Key] {
        KeyModifier.allCases.filter(modifiers.contains).map(\.key)
    }

    // Modifier keys go down in the order given; those already held stay held after the keys. A cancelled task leaves
    // what is down for its canceller to let up; another error lets the modifiers this pressed up first.
    private func press(_ keys: [Key], holding modifiers: [Key], in window: NSWindow) async throws {
        let added = modifiers.filter { modifier in
            !state.flags.contains(Self.flags(modifier))
        }
        var pressed: [Key] = []
        do {
            for modifier in added {
                try await down(modifier, in: window)
                pressed.append(modifier)
            }
            for key in keys {
                try await down(key, in: window)
                try await up(key, in: window)
            }
        } catch {
            if !(error is CancellationError) {
                for modifier in pressed.reversed() {
                    try? await up(modifier, in: window)
                }
            }
            throw error
        }
        for modifier in added.reversed() {
            try await up(modifier, in: window)
        }
    }

    private func holding(_ modifiers: [Key], in window: NSWindow, _ body: () async throws -> Void) async throws {
        let added = modifiers.filter { modifier in
            !state.flags.contains(Self.flags(modifier))
        }
        if !added.isEmpty {
            try await handOver(to: .keyboard)
            for modifier in added {
                try await down(modifier, in: window)
            }
        }
        try await handOver(to: .pointer)
        do {
            try await body()
        } catch {
            if !added.isEmpty, !(error is CancellationError) {
                try? await handOver(to: .keyboard)
                for modifier in added.reversed() {
                    try? await up(modifier, in: window)
                }
            }
            throw error
        }
        if !added.isEmpty {
            try await handOver(to: .keyboard)
            for modifier in added.reversed() {
                try await up(modifier, in: window)
            }
        }
    }

    // The view passes keyboard and pointer events to two devices that reach the guest each on its own path, so an
    // event on one can overtake an earlier one on the other: with a 1 ms pause, a shift-click arrived as shift, shift
    // up, click. Unlike the engine's devices, the framework's tell nothing of what the guest has taken. A cancelled task
    // stops here, with the device it had.
    private func handOver(to device: InputState.Device) async throws {
        guard let last = state.device, last != device else {
            state.device = device
            return
        }
        let interval = inputPathSignposter.beginInterval("handover", id: inputPathSignposter.makeSignpostID())
        defer { inputPathSignposter.endInterval("handover", interval) }
        try await state.pause(for: Self.handoverInterval)
        state.device = device
    }

    // Every key, modifier and button callers' actions hold goes up, as a takeover needs: keys first, then the
    // modifiers with their device flags, then after the handover the buttons where the pointer is. Caps Lock is a
    // toggle and stays as it is; the person's modifiers are theirs (ADR-0085).
    func releaseHeld() async {
        let keys = state.keys.sorted { $0.rawValue < $1.rawValue }
        let modifiers = Key.allCases.filter { key in
            key.modifier != nil && state.flags.contains(Self.flags(key))
        }
        let buttons = state.buttons
        guard let window = view.window else {
            state.keys = []
            state.flags.subtract(modifiers.reduce(into: NSEvent.ModifierFlags()) { $0.formUnion(Self.flags($1)) })
            state.buttons = []
            return
        }
        if !keys.isEmpty || !modifiers.isEmpty {
            try? await handOver(to: .keyboard)
        }
        for key in keys + modifiers {
            try? await up(key, in: window)
        }
        guard !buttons.isEmpty else { return }
        try? await handOver(to: .pointer)
        state.buttons = []
        for button in buttons {
            send(mouse: Self.upType(button), button: button, at: state.pointer ?? DisplayPoint(x: 0, y: 0), in: window)
        }
    }

    private func down(_ key: Key, in window: NSWindow) async throws {
        let code = try keyCode(key)
        try await state.changeKeyboard {
            try admit { keyGoesDown(key, code: code, in: window) }
        }
    }

    private func keyGoesDown(_ key: Key, code: Int, in window: NSWindow) {
        if key == .capsLock {
            // Each change of the Caps Lock flag is a press of the key.
            state.flags.formSymmetricDifference(.capsLock)
            send(key: .flagsChanged, code: code, flags: state.combinedFlags, in: window)
        } else if key.modifier != nil {
            state.flags.formUnion(Self.flags(key))
            send(key: .flagsChanged, code: code, flags: state.combinedFlags, in: window)
        } else {
            state.keys.insert(key)
            send(key: .keyDown, code: code, characters: Self.characters(key), flags: state.combinedFlags, in: window)
        }
    }

    // The hand-off of a view's input runs inside its gate, which refuses it once the view ended or its 10 seconds
    // passed; the rest of the input never reaches the gate.
    private func admit(_ handOff: () throws -> Void) throws {
        guard let deadline else { return try handOff() }
        guard try deadline.admit(handOff) == .delivered else { throw InputError.inputExpired }
    }

    private func up(_ key: Key, in window: NSWindow) async throws {
        let code = try keyCode(key)
        guard key != .capsLock else { return }
        try await state.changeKeyboard {
            if key.modifier != nil {
                state.flags.subtract(Self.flags(key))
                send(key: .flagsChanged, code: code, flags: state.combinedFlags, in: window)
            } else {
                state.keys.remove(key)
                send(key: .keyUp, code: code, characters: Self.characters(key), flags: state.combinedFlags, in: window)
            }
        }
    }

    private func send(
        key type: NSEvent.EventType,
        code: Int,
        characters: String = "",
        flags: NSEvent.ModifierFlags,
        in window: NSWindow
    ) {
        guard
            let event = NSEvent.keyEvent(
                with: type,
                location: .zero,
                modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: UInt16(code)
            )
        else { return }
        switch type {
        case .keyDown: view.keyDown(with: event)
        case .keyUp: view.keyUp(with: event)
        default: view.flagsChanged(with: event)
        }
    }

    // MARK: - Pointer

    // While a button is down the pointer drags.
    private func move(to point: DisplayPoint, in window: NSWindow) {
        state.pointer = point
        if let button = state.buttons.first {
            send(mouse: Self.draggedType(button), button: button, at: point, in: window)
        } else {
            send(mouse: .mouseMoved, button: .left, at: point, in: window)
        }
    }

    private func send(
        mouse type: NSEvent.EventType,
        button: MouseButton,
        at point: DisplayPoint,
        clickCount: Int = 1,
        in window: NSWindow
    ) {
        guard let copy = mouseEvent(type, at: point, clickCount: clickCount, in: window) else { return }
        // NSEvent.mouseEvent leaves the button number at 0; the view reads it to tell the buttons apart.
        copy.setIntegerValueField(.mouseEventButtonNumber, value: Int64(Self.buttonNumber(button) ?? 0))
        guard let event = NSEvent(cgEvent: copy) else { return }
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(type) {
            Self.logger.debug("button down \(point.x, privacy: .public),\(point.y, privacy: .public)")
        }
        switch type {
        case .mouseMoved: view.mouseMoved(with: event)
        case .leftMouseDown: view.mouseDown(with: event)
        case .leftMouseUp: view.mouseUp(with: event)
        case .leftMouseDragged: view.mouseDragged(with: event)
        case .rightMouseDown: view.rightMouseDown(with: event)
        case .rightMouseUp: view.rightMouseUp(with: event)
        case .rightMouseDragged: view.rightMouseDragged(with: event)
        case .otherMouseDown: view.otherMouseDown(with: event)
        case .otherMouseUp: view.otherMouseUp(with: event)
        default: view.otherMouseDragged(with: event)
        }
    }

    // The window's mouse event made a wheel event: `CGEvent(scrollWheelEvent2Source:)` alone has no window and the
    // location of the Mac's pointer. A wheel's detent: lines, no phase, no momentum, not continuous.
    private func send(wheel lines: (vertical: Int32, horizontal: Int32), at point: DisplayPoint, in window: NSWindow)
        throws
    {
        guard
            let wheel = CGEvent(
                scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: lines.vertical,
                wheel2: lines.horizontal, wheel3: 0),
            let scroll = mouseEvent(.mouseMoved, at: point, in: window)
        else { throw VirtualizationError.inputFailed("cannot create a scroll event") }
        scroll.type = .scrollWheel
        for (field, isFixedPoint) in Self.wheelFields {
            if isFixedPoint {
                scroll.setDoubleValueField(field, value: wheel.getDoubleValueField(field))
            } else {
                scroll.setIntegerValueField(field, value: wheel.getIntegerValueField(field))
            }
        }
        guard let event = NSEvent(cgEvent: scroll) else {
            throw VirtualizationError.inputFailed("cannot create a scroll event")
        }
        view.scrollWheel(with: event)
    }

    private static let wheelFields: [(CGEventField, isFixedPoint: Bool)] = [
        (.scrollWheelEventDeltaAxis1, false), (.scrollWheelEventDeltaAxis2, false),
        (.scrollWheelEventFixedPtDeltaAxis1, true), (.scrollWheelEventFixedPtDeltaAxis2, true),
        (.scrollWheelEventPointDeltaAxis1, false), (.scrollWheelEventPointDeltaAxis2, false),
        (.scrollWheelEventIsContinuous, false),
    ]

    private func mouseEvent(_ type: NSEvent.EventType, at point: DisplayPoint, clickCount: Int = 1, in window: NSWindow)
        -> CGEvent?
    {
        let isPress = [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(type)
        return NSEvent.mouseEvent(
            with: type,
            location: windowLocation(of: point),
            modifierFlags: state.combinedFlags,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: type == .mouseMoved ? 0 : clickCount,
            pressure: isPress ? 1 : 0
        )?.cgEvent?.copy()
    }

    // The centre of a guest pixel in window coordinates. The view maps its bounds onto the whole display.
    private func windowLocation(of point: DisplayPoint) -> NSPoint {
        let bounds = view.bounds
        let x = (Double(point.x) + 0.5) / Double(display.width) * bounds.width
        let fromTop = (Double(point.y) + 0.5) / Double(display.height) * bounds.height
        return view.convert(NSPoint(x: x, y: view.isFlipped ? fromTop : bounds.height - fromTop), to: nil)
    }

    // MARK: - Tables

    private static func downType(_ button: MouseButton) -> NSEvent.EventType {
        switch button {
        case .left: .leftMouseDown
        case .right: .rightMouseDown
        case .middle, .back, .forward: .otherMouseDown
        }
    }

    private static func upType(_ button: MouseButton) -> NSEvent.EventType {
        switch button {
        case .left: .leftMouseUp
        case .right: .rightMouseUp
        case .middle, .back, .forward: .otherMouseUp
        }
    }

    private static func draggedType(_ button: MouseButton) -> NSEvent.EventType {
        switch button {
        case .left: .leftMouseDragged
        case .right: .rightMouseDragged
        case .middle, .back, .forward: .otherMouseDragged
        }
    }

    // The framework's pointing device has three buttons: buttons 3 and 4 reach a Linux guest as the middle one.
    private static func buttonNumber(_ button: MouseButton) -> Int? {
        switch button {
        case .left: 0
        case .right: 1
        case .middle: 2
        case .back, .forward: nil
        }
    }

    // The device-independent flag and the device-dependent one of the left or right key.
    static func flags(_ key: Key) -> NSEvent.ModifierFlags {
        let independent: NSEvent.ModifierFlags =
            switch key.modifier {
            case .shift: .shift
            case .control: .control
            case .option: .option
            case .command: .command
            case nil: []
            }
        return independent.union(NSEvent.ModifierFlags(rawValue: MacKeyCodes.deviceFlag(of: key) ?? 0))
    }

    static func characters(_ key: Key) -> String {
        switch key {
        case .return: "\r"
        case .tab: "\t"
        case .space: " "
        case .delete: "\u{7F}"
        case .escape: "\u{1B}"
        default: key.rawValue.count == 1 ? key.rawValue : ""
        }
    }

    // Apple's keyboards have no Print Screen, Scroll Lock, Pause or F21 to F24, so neither has the framework's virtual
    // keyboard; its USB keyboard drops some keys Apple's have too.
    private func keyCode(_ key: Key) throws -> Int {
        guard let code = keyboard.code(of: key) else { throw InputError.unsupportedKey(key) }
        return Int(code)
    }
}

// The machine's pointing device: the Mac trackpad for a macOS guest, a USB one for the others (ADR-0067).
enum FrameworkPointer: Hashable, Sendable {
    // A Mac wheel's detent is a line; with a macOS guest's natural scrolling a positive line scrolls down and right.
    case trackpad
    // The framework reports a line to Linux as 10 units of `REL_WHEEL_HI_RES`, and Linux counts 120 a notch. A
    // positive line scrolls up and right.
    case usb

    init(_ devices: [VZPointingDeviceConfiguration]) {
        self = devices.contains { $0 is VZMacTrackpadConfiguration } ? .trackpad : .usb
    }

    func lines(deltaX: Double, deltaY: Double) -> (vertical: Int32, horizontal: Int32) {
        switch self {
        case .trackpad: (Self.wholeLines(deltaY), Self.wholeLines(deltaX))
        case .usb: (Self.wholeLines(-deltaY * 12), Self.wholeLines(deltaX * 12))
        }
    }

    var mostLinesAWheel: Int32 {
        switch self {
        // 1000 lines scrolled a macOS guest; 12000 trapped the framework.
        case .trackpad: 1000
        // Linux sums `REL_WHEEL_HI_RES`, 10 a line, in 16 bits with up to 119 a notch left: 272 notches.
        case .usb: 3264
        }
    }

    // A scroll's wheel events, none with more lines than the device's report takes.
    func wheels(deltaX: Double, deltaY: Double) -> [(vertical: Int32, horizontal: Int32)] {
        let (vertical, horizontal) = lines(deltaX: deltaX, deltaY: deltaY)
        let most = mostLinesAWheel
        let count = max(1, (max(abs(vertical), abs(horizontal)) + most - 1) / most)
        return (0..<count).map { index in
            (Self.part(of: vertical, index, most), Self.part(of: horizontal, index, most))
        }
    }

    private static func part(of lines: Int32, _ index: Int32, _ most: Int32) -> Int32 {
        lines.signum() * min(most, max(0, abs(lines) - index * most))
    }

    // A part of a line still turns the wheel a line.
    static func wholeLines(_ lines: Double) -> Int32 {
        let nearest = lines.rounded()
        return Int32(abs(lines - nearest) <= 1e-6 ? nearest : lines.rounded(.awayFromZero))
    }
}

// The machine's keyboard: a Mac's for a macOS guest, a USB one for the others.
enum FrameworkKeyboard: Hashable, Sendable {
    case mac, usb

    init(_ keyboards: [VZKeyboardConfiguration]) {
        self = keyboards.contains { $0 is VZMacKeyboardConfiguration } ? .mac : .usb
    }

    func code(of key: Key) -> UInt16? {
        guard self == .mac || !MacKeyCodes.droppedByTheFrameworksUSBKeyboard.contains(key) else { return nil }
        return MacKeyCodes.code(of: key)
    }
}

// The keys and buttons agents hold down between actions, the modifiers the person holds, where the pointer is, the
// device input last went to, and when the keyboard last changed, on the clock its turns count.
@MainActor
final class InputState {
    enum Device {
        case keyboard, pointer
    }

    var flags = NSEvent.ModifierFlags(rawValue: UInt(NX_NONCOALSESCEDMASK))
    var personModifiers: Set<Key> = []
    // Keys other than modifiers that callers' actions hold down.
    var keys: Set<Key> = []
    var buttons: [MouseButton] = []
    var pointer: DisplayPoint?
    var device: Device?
    private var lastTurn: Duration?
    private var lastKeyChange: Duration?
    // Time since the state was made, which tests hold still or move.
    private let elapsed: @Sendable () -> Duration
    private let sleepUntil: @Sendable (Duration) async throws -> Void
    // A 1 ms sleep let the view deliver every keystroke where a yield did not (ADR-0011).
    static let leastGap = Duration.milliseconds(1)

    init<C: Clock<Duration>>(clock: C = ContinuousClock()) {
        let start = clock.now
        elapsed = { start.duration(to: clock.now) }
        sleepUntil = { try await clock.sleep(until: start.advanced(by: $0), tolerance: .microseconds(500)) }
    }

    var combinedFlags: NSEvent.ModifierFlags {
        personModifiers.reduce(flags) { $0.union(InputSynthesizer.flags($1)) }
    }

    // One change a key interval, never two in a run-loop turn: the view loses part of a burst (ADR-0011, ADR-0066).
    func changeKeyboard(_ change: () throws -> Void) async throws {
        let now = elapsed()
        let turn = lastTurn.map { max($0 + InputAction.keyInterval, now) } ?? now
        lastTurn = turn
        while true {
            let wakes = lastKeyChange.map { max(turn, $0 + Self.leastGap) } ?? turn
            guard wakes > elapsed() else { break }
            try await sleepUntil(wakes)
        }
        try change()
        lastKeyChange = elapsed()
    }

    func pause(for interval: Duration) async throws {
        try await sleepUntil(elapsed() + interval)
    }
}
