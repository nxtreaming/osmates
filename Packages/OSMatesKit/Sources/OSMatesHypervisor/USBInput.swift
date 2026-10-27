import Foundation
import OSMatesDomain
import Synchronization
import os

// The machine's USB keyboard and tablet, and the reports that input actions become. Keys and buttons stay down until
// an action lets them up, as on real hardware.
final class USBInput: Sendable {
    let keyboard = USBHIDDevice(.keyboard)
    let tablet = USBHIDDevice(.tablet)
    // Positions between two points of a drag, so that the guest sees the pointer move while the button is down.
    static let dragSteps = 8
    private let held = Mutex(Held())
    private let keyInterval: Duration
    // How long input waits for a device while the guest resumes its port (ADR-0059).
    private let wakeTimeout: Duration
    private let idleTimeout: Duration
    // The count of each device's reports the guest had taken when input last stopped waiting for it.
    private let stalls = Mutex<[ObjectIdentifier: Int]>([:])
    private let keyboardSlot = Mutex<ContinuousClock.Instant?>(nil)

    init(
        keyInterval: Duration = InputAction.keyInterval, wakeTimeout: Duration = .seconds(1),
        idleTimeout: Duration = USBInput.idleTimeout
    ) {
        self.keyInterval = keyInterval
        self.wakeTimeout = wakeTimeout
        self.idleTimeout = idleTimeout
    }

    private struct Held {
        var modifiers: UInt8 = 0
        var keys: [UInt8] = []
        var buttons: UInt8 = 0
        var pointer: DisplayPoint?
    }

    // A request's key presses, and the time its keyboard spent waiting for the guest and the pace (ADR-0066).
    private final class Typing {
        let budget: Duration
        let presses: Int
        var waited = Duration.zero
        var pressed = 0

        init(_ actions: [InputAction]) {
            budget = InputAction.keyboardBudget(of: actions)
            presses = actions.reduce(0) { count, action in
                switch action {
                case .press, .keyDown: count + 1
                case .type(let text): count + text.count
                default: count
                }
            }
        }
    }

    var pointer: DisplayPoint? {
        held.withLock { $0.pointer }
    }

    // How long input waits for a guest that takes none of a device's reports, as one without a driver for it.
    static let idleTimeout = Duration.milliseconds(100)
    // The order of a takeover's lines: the window's pointer arriving, then the press (ADR-0085).
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "input")
    private static let paceTolerance = Duration.microseconds(500)

    // One request, whose keys keep the pace within its budget. `width` and `height` are the display's current size,
    // which points are in.
    func perform(_ actions: [InputAction], width: Int, height: Int) async throws {
        let typing = Typing(actions)
        for action in actions {
            try await sendReports(of: action, width: width, height: height, typing: typing)
            try await wait(for: keyboard, toHoldAtMost: 0)
            try await wait(for: tablet, toHoldAtMost: 0)
        }
    }

    private func sendReports(of action: InputAction, width: Int, height: Int, typing: Typing) async throws {
        for point in action.points {
            guard point.x >= 0, point.y >= 0, point.x < width, point.y < height else {
                throw InputError.pointOutsideDisplay(point, width: width, height: height)
            }
        }
        switch action {
        case .press(let keystroke):
            try await holding(keystroke.modifiers, typing) {
                try await press(keystroke.key, typing)
            }
        case .keyDown(let key):
            try await down(key, typing)
            typing.pressed += 1
        case .keyUp(let key):
            try await up(key, typing)
        case .type(let text):
            for run in try USKeyboardLayout.runs(typing: text) {
                try await holding(run.modifiers, typing) {
                    for key in run.keys {
                        try await press(key, typing)
                    }
                }
            }
        case .paste:
            throw HypervisorError.unsupported("pasting without the guest agent")
        case .move(let point):
            try await report(at: point, width: width, height: height)
        case .click(let point, let button, let count, let modifiers):
            try await holding(modifiers, typing) {
                try await report(at: point, width: width, height: height)
                for _ in 0..<count {
                    try await self.button(button, isDown: true, at: point, width: width, height: height)
                    try await self.button(button, isDown: false, at: point, width: width, height: height)
                }
            }
        case .buttonDown(let button, let point):
            try await self.button(button, isDown: true, at: point, width: width, height: height)
        case .buttonUp(let button, let point):
            try await self.button(button, isDown: false, at: point, width: width, height: height)
        case .drag(let path, let button, let modifiers):
            try await holding(modifiers, typing) {
                try await report(at: path[0], width: width, height: height)
                try await self.button(button, isDown: true, at: path[0], width: width, height: height)
                for (start, end) in zip(path, path.dropFirst()) {
                    for step in 1...Self.dragSteps {
                        let fraction = Double(step) / Double(Self.dragSteps)
                        let point = DisplayPoint(
                            x: start.x + Int((Double(end.x - start.x) * fraction).rounded()),
                            y: start.y + Int((Double(end.y - start.y) * fraction).rounded()))
                        try await report(at: point, width: width, height: height)
                    }
                }
                try await self.button(button, isDown: false, at: path[path.count - 1], width: width, height: height)
            }
        case .scroll(let point, let deltaX, let deltaY, let modifiers):
            try await holding(modifiers, typing) {
                try await report(at: point, width: width, height: height)
                // A positive wheel value scrolls up, a positive pan value right; a report holds at most 127 notches.
                var wheel = -Self.notches(deltaY)
                var pan = Self.notches(deltaX)
                while wheel != 0 || pan != 0 {
                    let notches = (Int8(clamping: wheel), Int8(clamping: pan))
                    try await report(at: point, width: width, height: height, wheel: notches.0, pan: notches.1)
                    wheel -= Int(notches.0)
                    pan -= Int(notches.1)
                }
            }
        }
    }

    // A restored guest holds what the saved reports had down, and this host nothing: one report lets it all go, after
    // the reports that wait (ADR-0064).
    func releaseAfterRestore() {
        held.withLock { $0 = Held() }
        if keyboard.currentReport.contains(where: { $0 != 0 }) {
            keyboard.send(Self.keyboardReport(modifiers: 0))
        }
        let pointer = tablet.currentReport
        if pointer.first != 0, let released = Self.withNothingDown(pointer) {
            tablet.send(released)
        }
    }

    // Every key and button goes up at once, in place of the reports the guest has yet to read, so that a takeover's
    // release never waits behind the input it stops; the tablet stays where it was. A cancelled request leaves what it
    // pressed for this (ADR-0085).
    func releaseAll() {
        held.withLock { held in
            held.modifiers = 0
            held.keys = []
            held.buttons = 0
        }
        keyboard.replaceUnread(with: Self.keyboardReport(modifiers: 0))
        if let released = Self.withNothingDown(tablet.currentReport) {
            tablet.replaceUnread(with: released)
        }
    }

    // The guest moves its pointer when its display changes mode, to where it chooses; input places it again.
    func forgetPointer() {
        held.withLock { $0.pointer = nil }
    }

    // The wheel turns in whole notches; a part of one turns it by one.
    private static func notches(_ delta: Double) -> Int {
        delta == 0 ? 0 : Int(abs(delta).rounded(.up)) * (delta < 0 ? -1 : 1)
    }

    private func press(_ key: Key, _ typing: Typing) async throws {
        try await down(key, typing)
        typing.pressed += 1
        try await up(key, typing)
    }

    // Modifiers already held stay held afterwards. A cancelled task leaves what is down for its canceller to let up;
    // another error lets the modifiers this pressed up first.
    private func holding(_ modifiers: Set<KeyModifier>, _ typing: Typing, _ body: () async throws -> Void)
        async throws
    {
        let held = held.withLock { $0.modifiers }
        let added = KeyModifier.allCases.filter(modifiers.contains).map(\.key).filter { key in
            Self.modifierBit(key).map { held & $0 == 0 } ?? true
        }
        var pressed: [Key] = []
        do {
            for key in added {
                try await down(key, typing)
                pressed.append(key)
            }
            try await body()
        } catch {
            if !(error is CancellationError) {
                for key in pressed.reversed() {
                    try? await up(key, typing)
                }
            }
            throw error
        }
        for key in added.reversed() {
            try await up(key, typing)
        }
    }

    // A key goes down only within its request's budget; a key up always goes, so that nothing stays down.
    private func down(_ key: Key, _ typing: Typing) async throws {
        try await keyboardTurn(typing)
        guard typing.waited <= typing.budget else {
            throw InputError.keysTakenTooSlowly(pressed: typing.pressed, of: typing.presses)
        }
        sendKeyboard { held in
            if let bit = Self.modifierBit(key) {
                held.modifiers |= bit
            } else if !held.keys.contains(Self.usage(key)), held.keys.count < 6 {
                held.keys.append(Self.usage(key))
            }
        }
    }

    private func up(_ key: Key, _ typing: Typing) async throws {
        try await keyboardTurn(typing)
        sendKeyboard { held in
            if let bit = Self.modifierBit(key) {
                held.modifiers &= ~bit
            } else {
                held.keys.removeAll { $0 == Self.usage(key) }
            }
        }
    }

    private func sendKeyboard(_ change: (inout Held) -> Void) {
        let report = held.withLock { held in
            change(&held)
            return Self.keyboardReport(modifiers: held.modifiers, keys: held.keys)
        }
        keyboard.send(report)
    }

    private func report(at point: DisplayPoint, width: Int, height: Int, wheel: Int8 = 0, pan: Int8 = 0) async throws {
        try await tabletTurn()
        let report = held.withLock { held in
            held.pointer = point
            return Self.tabletReport(point, width: width, height: height, buttons: held.buttons, wheel: wheel, pan: pan)
        }
        tablet.send(report)
    }

    private func button(_ button: MouseButton, isDown: Bool, at point: DisplayPoint, width: Int, height: Int)
        async throws
    {
        try await tabletTurn()
        let report = held.withLock { held in
            if isDown { held.buttons |= Self.bit(button) } else { held.buttons &= ~Self.bit(button) }
            held.pointer = point
            return Self.tabletReport(point, width: width, height: height, buttons: held.buttons)
        }
        if isDown {
            Self.logger.debug("button down \(point.x, privacy: .public),\(point.y, privacy: .public)")
        }
        tablet.send(report)
    }

    // The guest polls the keyboard and the tablet each on its own, so a report on one could overtake an earlier one on
    // the other, and a shift-click arrive as shift, shift up, click. A report waits until the guest has taken the other
    // device's. The keyboard's then waits for the guest to take its last report and for its slot, a key interval after
    // the last slot and never before now, so that the guest's delays do not add up (ADR-0066). The tablet's waits for
    // room in its queue.
    private func keyboardTurn(_ typing: Typing) async throws {
        try await wait(for: tablet, toHoldAtMost: 0)
        let started = ContinuousClock.now
        defer { typing.waited += ContinuousClock.now - started }
        if keyboard.isRead {
            try await waitForTheKeyboard(until: started + (typing.budget - typing.waited))
        } else {
            try await wait(for: keyboard, toHoldAtMost: 0)
        }
        guard keyInterval > .zero else { return }
        let slot = keyboardSlot.withLock { last in
            let now = ContinuousClock.now
            let slot = last.map { max($0 + keyInterval, now) } ?? now
            last = slot
            return slot
        }
        try await Task.sleep(until: slot, tolerance: Self.paceTolerance, clock: .continuous)
    }

    // A guest that stops taking a keyboard it reads is held or busy, so no memo: a backlog would reach it 1 ms apart.
    private func waitForTheKeyboard(until deadline: ContinuousClock.Instant) async throws {
        while keyboard.backlog.waiting > 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    private func tabletTurn() async throws {
        try await wait(for: keyboard, toHoldAtMost: 0)
        try await wait(for: tablet, toHoldAtMost: USBHIDDevice.queueLimit - 1)
    }

    // Progress based: input waits as long as the guest takes reports; a guest that never polls costs one timeout.
    private func wait(for device: USBHIDDevice, toHoldAtMost limit: Int) async throws {
        let id = ObjectIdentifier(device)
        var last = device.backlog
        guard last.waiting > limit, stalls.withLock({ $0[id] }) != last.taken else { return }
        var progress = ContinuousClock.now
        var wasWaking = device.isWaking
        while true {
            try await Task.sleep(for: .milliseconds(1))
            let backlog = device.backlog
            guard backlog.waiting > limit else { return }
            let now = ContinuousClock.now
            let isWaking = device.isWaking
            // After U0 the guest still needs its resume recovery (USB 2.0, 7.1.7.7) and a doorbell.
            if backlog.taken != last.taken || wasWaking && !isWaking {
                progress = now
            }
            last = backlog
            wasWaking = isWaking
            if now - progress >= (isWaking ? wakeTimeout : idleTimeout) {
                stalls.withLock { $0[id] = backlog.taken }
                return
            }
        }
    }

    // MARK: - Reports

    // The boot keyboard report (HID 1.11, appendix B.1): modifiers, a reserved byte and up to six keys.
    static func keyboardReport(modifiers: UInt8, keys: [UInt8] = []) -> Data {
        Data([modifiers, 0] + keys.prefix(6) + [UInt8](repeating: 0, count: 6 - min(keys.count, 6)))
    }

    // Buttons, absolute X and Y from 0 to 32767 at the centre of the pixel, the wheel and the horizontal pan.
    static func tabletReport(
        _ point: DisplayPoint, width: Int, height: Int, buttons: UInt8, wheel: Int8 = 0, pan: Int8 = 0
    ) -> Data {
        let x = UInt16(((Double(point.x) + 0.5) / Double(width) * 32767).rounded())
        let y = UInt16(((Double(point.y) + 0.5) / Double(height) * 32767).rounded())
        return Data([buttons, UInt8(x & 0xFF), UInt8(x >> 8), UInt8(y & 0xFF), UInt8(y >> 8)])
            + Data([UInt8(bitPattern: wheel), UInt8(bitPattern: pan)])
    }

    // A tablet report where it was, with no button down and the wheel and pan still.
    static func withNothingDown(_ report: Data) -> Data? {
        guard report.count >= 7 else { return nil }
        var report = report
        report[report.startIndex] = 0
        report[report.startIndex + 5] = 0
        report[report.startIndex + 6] = 0
        return report
    }

    private static func bit(_ button: MouseButton) -> UInt8 {
        switch button {
        case .left: 1
        case .right: 2
        case .middle: 4
        case .back: 8
        case .forward: 16
        }
    }

    // The modifier keys are bits of the report's first byte; Command is the GUI key, which Windows calls the Windows
    // key.
    private static func modifierBit(_ key: Key) -> UInt8? {
        switch key {
        case .control: 0x01
        case .shift: 0x02
        case .option: 0x04
        case .command: 0x08
        case .rightControl: 0x10
        case .rightShift: 0x20
        case .rightOption: 0x40
        case .rightCommand: 0x80
        default: nil
        }
    }

    // Usages on the Keyboard/Keypad page (HID Usage Tables 1.5, chapter 10).
    static func usage(_ key: Key) -> UInt8 {
        switch key {
        case .a: 0x04
        case .b: 0x05
        case .c: 0x06
        case .d: 0x07
        case .e: 0x08
        case .f: 0x09
        case .g: 0x0A
        case .h: 0x0B
        case .i: 0x0C
        case .j: 0x0D
        case .k: 0x0E
        case .l: 0x0F
        case .m: 0x10
        case .n: 0x11
        case .o: 0x12
        case .p: 0x13
        case .q: 0x14
        case .r: 0x15
        case .s: 0x16
        case .t: 0x17
        case .u: 0x18
        case .v: 0x19
        case .w: 0x1A
        case .x: 0x1B
        case .y: 0x1C
        case .z: 0x1D
        case .digit1: 0x1E
        case .digit2: 0x1F
        case .digit3: 0x20
        case .digit4: 0x21
        case .digit5: 0x22
        case .digit6: 0x23
        case .digit7: 0x24
        case .digit8: 0x25
        case .digit9: 0x26
        case .digit0: 0x27
        case .return: 0x28
        case .escape: 0x29
        case .delete: 0x2A
        case .tab: 0x2B
        case .space: 0x2C
        case .minus: 0x2D
        case .equal: 0x2E
        case .leftBracket: 0x2F
        case .rightBracket: 0x30
        case .backslash: 0x31
        case .semicolon: 0x33
        case .quote: 0x34
        case .grave: 0x35
        case .comma: 0x36
        case .period: 0x37
        case .slash: 0x38
        case .f1: 0x3A
        case .f2: 0x3B
        case .f3: 0x3C
        case .f4: 0x3D
        case .f5: 0x3E
        case .f6: 0x3F
        case .f7: 0x40
        case .f8: 0x41
        case .f9: 0x42
        case .f10: 0x43
        case .f11: 0x44
        case .f12: 0x45
        case .home: 0x4A
        case .pageUp: 0x4B
        case .forwardDelete: 0x4C
        case .end: 0x4D
        case .pageDown: 0x4E
        case .right: 0x4F
        case .left: 0x50
        case .down: 0x51
        case .up: 0x52
        case .printScreen: 0x46
        case .scrollLock: 0x47
        case .pause: 0x48
        case .insert: 0x49
        case .capsLock: 0x39
        case .numLock: 0x53
        case .keypadDivide: 0x54
        case .keypadMultiply: 0x55
        case .keypadMinus: 0x56
        case .keypadPlus: 0x57
        case .keypadEnter: 0x58
        case .keypad1: 0x59
        case .keypad2: 0x5A
        case .keypad3: 0x5B
        case .keypad4: 0x5C
        case .keypad5: 0x5D
        case .keypad6: 0x5E
        case .keypad7: 0x5F
        case .keypad8: 0x60
        case .keypad9: 0x61
        case .keypad0: 0x62
        case .keypadDecimal: 0x63
        case .intlBackslash: 0x64
        case .menu: 0x65
        case .keypadEqual: 0x67
        case .f13: 0x68
        case .f14: 0x69
        case .f15: 0x6A
        case .f16: 0x6B
        case .f17: 0x6C
        case .f18: 0x6D
        case .f19: 0x6E
        case .f20: 0x6F
        case .f21: 0x70
        case .f22: 0x71
        case .f23: 0x72
        case .f24: 0x73
        case .keypadComma: 0x85
        case .intlRo: 0x87
        case .kanaMode: 0x88
        case .intlYen: 0x89
        case .convert: 0x8A
        case .nonConvert: 0x8B
        case .lang1: 0x90
        case .lang2: 0x91
        case .control: 0xE0
        case .shift: 0xE1
        case .option: 0xE2
        case .command: 0xE3
        case .rightControl: 0xE4
        case .rightShift: 0xE5
        case .rightOption: 0xE6
        case .rightCommand: 0xE7
        }
    }
}

extension USBHIDDevice.Profile {
    // A boot keyboard, with the report descriptor of HID 1.11 appendix E.6.
    static let keyboard = Self(
        id: DeviceIdentifiers.keyboard, name: "OSMates USB Keyboard", serial: "1", subclass: 1, bootProtocol: 1,
        reportDescriptor: [
            0x05, 0x01, 0x09, 0x06, 0xA1, 0x01,
            // Eight modifier bits, then a reserved byte.
            0x05, 0x07, 0x19, 0xE0, 0x29, 0xE7, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x08, 0x81, 0x02,
            0x95, 0x01, 0x75, 0x08, 0x81, 0x01,
            // Five LEDs out, padded to a byte.
            0x95, 0x05, 0x75, 0x01, 0x05, 0x08, 0x19, 0x01, 0x29, 0x05, 0x91, 0x02,
            0x95, 0x01, 0x75, 0x03, 0x91, 0x01,
            // Six key codes, every usage of the page's byte (HID 1.11 section 5.10: a value past the maximum changes
            // nothing). Logical Maximum is signed, so 255 takes two bytes.
            0x95, 0x06, 0x75, 0x08, 0x15, 0x00, 0x26, 0xFF, 0x00, 0x05, 0x07, 0x19, 0x00, 0x29, 0xFF, 0x81, 0x00,
            0xC0,
        ],
        reportLength: 8, outputLength: 1)

    // An absolute pointer: five buttons (left, right, middle, back, forward), X and Y from 0 to 32767, a wheel and a
    // horizontal pan.
    static let tablet = Self(
        id: DeviceIdentifiers.tablet, name: "OSMates USB Tablet", serial: "2", subclass: 0, bootProtocol: 0,
        reportDescriptor: [
            0x05, 0x01, 0x09, 0x02, 0xA1, 0x01, 0x09, 0x01, 0xA1, 0x00,
            0x05, 0x09, 0x19, 0x01, 0x29, 0x05, 0x15, 0x00, 0x25, 0x01, 0x95, 0x05, 0x75, 0x01, 0x81, 0x02,
            0x95, 0x01, 0x75, 0x03, 0x81, 0x01,
            0x05, 0x01, 0x09, 0x30, 0x09, 0x31, 0x15, 0x00, 0x26, 0xFF, 0x7F, 0x35, 0x00, 0x46, 0xFF, 0x7F,
            0x75, 0x10, 0x95, 0x02, 0x81, 0x02,
            0x05, 0x01, 0x09, 0x38, 0x15, 0x81, 0x25, 0x7F, 0x35, 0x00, 0x45, 0x00, 0x75, 0x08, 0x95, 0x01,
            0x81, 0x06,
            0x05, 0x0C, 0x0A, 0x38, 0x02, 0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x01, 0x81, 0x06,
            0xC0, 0xC0,
        ],
        reportLength: 7)
}
