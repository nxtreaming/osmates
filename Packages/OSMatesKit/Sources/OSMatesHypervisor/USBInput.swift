import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization
import os

// The worker's phases of an agent's input (ADR-0074 point 16).
let inputPathSignposter = OSSignposter(subsystem: "com.osmates.OSMates", category: "input-path")

// The machine's USB keyboard, tablet and relative mouse, and the reports that input actions become. Keys and buttons
// stay down until an action lets them up, as on real hardware.
final class USBInput: Sendable {
    let keyboard = USBHIDDevice(.keyboard)
    let tablet = USBHIDDevice(.tablet)
    let mouse = USBHIDDevice(.mouse)
    // Positions between two points of a drag, so that the guest sees the pointer move while the button is down.
    static let dragSteps = 8
    private let held = Mutex(Held())
    private let keyInterval: Duration
    // How long input waits for a device while the guest resumes its port (ADR-0059).
    private let wakeTimeout: Duration
    private let idleTimeout: Duration
    // The count of each device's reports the guest had taken when input last stopped waiting for it.
    private let stalls = Mutex<[ObjectIdentifier: Int]>([:])
    private let keyboardSlot = Mutex<Duration?>(nil)
    // Time since the input was made on the clock its keyboard slots and device waits count, and on the one its
    // requests' keyboard budgets count; tests hold them still or move them.
    private let elapsed: @Sendable () -> Duration
    private let sleepUntil: @Sendable (Duration) async throws -> Void
    private let budgetElapsed: @Sendable () -> Duration
    // How long ago a hold of every vCPU last ended, which each request's signpost carries.
    private let sinceHold: @Sendable () -> Duration?

    init<C: Clock<Duration>, B: Clock<Duration>>(
        keyInterval: Duration = InputAction.keyInterval, wakeTimeout: Duration = .seconds(1),
        idleTimeout: Duration = USBInput.idleTimeout, clock: C = ContinuousClock(), budgetClock: B = ContinuousClock(),
        sinceHold: @escaping @Sendable () -> Duration? = { nil }
    ) {
        self.keyInterval = keyInterval
        self.wakeTimeout = wakeTimeout
        self.idleTimeout = idleTimeout
        self.sinceHold = sinceHold
        let start = clock.now
        elapsed = { start.duration(to: clock.now) }
        sleepUntil = { try await clock.sleep(until: start.advanced(by: $0), tolerance: USBInput.paceTolerance) }
        let budgetStart = budgetClock.now
        budgetElapsed = { budgetStart.duration(to: budgetClock.now) }
    }

    private struct Held {
        var modifiers: UInt8 = 0
        var keys: [UInt8] = []
        var buttons: UInt8 = 0
        var pointer: DisplayPoint?
        // A pinch pressed left Control, which its end lets go (ADR-0113).
        var pinchPressedControl = false
    }

    // A request's key presses, and the time its keyboard spent waiting for the guest and the pace (ADR-0066).
    private final class Typing {
        let budget: Duration
        let presses: Int
        var waited = Duration.zero
        var pressed = 0
        // A view's input: each report that presses, moves or scrolls goes only through its gate (ADR-0174).
        var deadline: InputDeadline?

        init(_ actions: [InputAction]) {
            budget = InputAction.keyboardBudget(of: actions)
            presses = actions.reduce(0) { count, action in
                switch action {
                case .press, .keyDown: count + 1
                case .type(let text): count + text.count
                case .keystrokes(let runs): count + runs.reduce(0) { $0 + $1.keys.count }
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
    func perform(_ actions: [InputAction], width: Int, height: Int, deadline: InputDeadline? = nil) async throws {
        let interval = inputPathSignposter.beginInterval(
            "synthesize", id: inputPathSignposter.makeSignpostID(), "\(actions.caseNames, privacy: .public)")
        let (before, afterHold) = (tablet.backlog, sinceHold())
        var (waited, waking) = (Duration.zero, false)
        defer {
            let (after, didWake, tabletWait) = (tablet.backlog, waking, waited)
            let line = {
                Self.tabletLine(before: before, after: after, waking: didWake, waited: tabletWait, sinceHold: afterHold)
            }
            // Log interpolations are evaluated only when the signpost or the debug level is on.
            inputPathSignposter.endInterval("synthesize", interval, "\(line(), privacy: .public)")
            Self.logger.debug("\(line(), privacy: .public)")
        }
        let typing = Typing(actions)
        typing.deadline = deadline
        for action in actions {
            try await sendReports(of: action, width: width, height: height, typing: typing)
            try await wait(for: keyboard, toHoldAtMost: 0)
            let waiting = elapsed()
            // Waking needs reports waiting, so it is read once they are queued.
            waking = waking || tablet.isWaking
            try await wait(for: tablet, toHoldAtMost: 0)
            waited += elapsed() - waiting
        }
    }

    // A request's tablet: its reports waiting and taken before and after, whether its port was waking, the wait for
    // the guest to take them, and the time since a hold of every vCPU ended.
    static func tabletLine(
        before: (waiting: Int, taken: Int), after: (waiting: Int, taken: Int), waking: Bool, waited: Duration,
        sinceHold: Duration?
    ) -> String {
        let milliseconds = { (duration: Duration) in String(format: "%.1f ms", duration / .milliseconds(1)) }
        return "tablet \(before.waiting) waiting \(before.taken) taken, then \(after.waiting) waiting "
            + "\(after.taken) taken; \(waking ? "waking" : "not waking"); waited \(milliseconds(waited)); "
            + (sinceHold.map { "\(milliseconds($0)) after a hold" } ?? "no hold yet")
    }

    private func sendReports(of action: InputAction, width: Int, height: Int, typing: Typing) async throws {
        for point in action.points {
            guard point.x >= 0, point.y >= 0, point.x < width, point.y < height else {
                throw InputError.pointOutsideDisplay(point, width: width, height: height)
            }
        }
        switch action {
        case .press(let keystroke):
            try await holding(Self.keys(keystroke.modifiers), typing) {
                try await press(keystroke.key, typing)
            }
        case .keyDown(let key):
            try await down(key, typing)
            typing.pressed += 1
        case .keyUp(let key):
            try await up(key, typing)
        case .type(let text):
            try await type(try USKeyboardLayout.runs(typing: text), typing)
        case .keystrokes(let runs):
            try await type(runs, typing)
        case .paste:
            throw HypervisorError.unsupported("pasting without the guest agent")
        case .move(let point):
            try await report(at: point, width: width, height: height, deadline: typing.deadline)
        case .click(let point, let button, let count, let modifiers):
            try await holding(Self.keys(modifiers), typing) {
                try await report(at: point, width: width, height: height)
                for _ in 0..<count {
                    try await self.button(button, isDown: true, at: point, width: width, height: height)
                    try await self.button(button, isDown: false, at: point, width: width, height: height)
                }
            }
        case .buttonDown(let button, let point):
            try await self.button(
                button, isDown: true, at: point, width: width, height: height, deadline: typing.deadline)
        case .buttonUp(let button, let point):
            try await self.button(button, isDown: false, at: point, width: width, height: height)
        case .drag(let path, let button, let modifiers):
            try await holding(Self.keys(modifiers), typing) {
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
            try await holding(Self.keys(modifiers), typing) {
                try await report(at: point, width: width, height: height, deadline: typing.deadline)
                for wheel in Self.wheels(deltaX: deltaX, deltaY: deltaY, wheelResolution(ofMouse: false)) {
                    try await report(
                        at: point, width: width, height: height, wheel: wheel.0, pan: wheel.1, deadline: typing.deadline
                    )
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
        if PointerReport.buttons(of: pointer) != 0, let released = Self.withNothingDown(pointer) {
            tablet.send(released)
        }
        if PointerReport.buttons(of: mouse.currentReport) != 0 {
            mouse.send(Self.mouseReport(buttons: 0))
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
            held.pinchPressedControl = false
        }
        keyboard.replaceUnread(with: Self.keyboardReport(modifiers: 0))
        if let released = Self.withNothingDown(tablet.currentReport) {
            tablet.replaceUnread(with: released)
        }
        mouse.replaceUnread(with: Self.mouseReport(buttons: 0))
    }

    // The guest moves its pointer when its display changes mode, to where it chooses; input places it again.
    func forgetPointer() {
        held.withLock { $0.pointer = nil }
    }

    // A wheel's units a notch on each axis: 120 once the guest set its Resolution Multiplier to 1, else 1.
    struct WheelResolution: Hashable, Sendable {
        var vertical: Int
        var horizontal: Int

        static let whole = Self(vertical: 1, horizontal: 1)
    }

    func wheelResolution(ofMouse: Bool) -> WheelResolution {
        Self.wheelResolution(of: ofMouse ? mouse : tablet)
    }

    // A value of 2 or 3, outside the logical range, counts as a whole detent.
    private static func wheelResolution(of device: USBHIDDevice) -> WheelResolution {
        guard let feature = device.feature(PointerReport.multipliers), feature.count == 2 else { return .whole }
        let value = feature[feature.startIndex + 1]
        return WheelResolution(vertical: value & 0x03 == 1 ? 120 : 1, horizontal: value >> 2 & 0x03 == 1 ? 120 : 1)
    }

    // A part of a unit turns the wheel by one.
    static func units(_ notches: Double, multiplier: Int) -> Int {
        let units = notches * Double(multiplier)
        if abs(units - units.rounded()) < 1e-6 { return Int(units.rounded()) }
        return Int(units.rounded(.awayFromZero))
    }

    // Whole notches first and the part last: a report carries at most the largest multiple of the multiplier that
    // fits in the 8-bit field, so an application that counts whole detents a message sees one a notch.
    static func wheelReports(units: Int, multiplier: Int) -> [Int] {
        let most = 127 / multiplier * multiplier
        var left = units
        var reports: [Int] = []
        while left != 0 {
            let report = left < 0 ? max(left, -most) : min(left, most)
            reports.append(report)
            left -= report
        }
        return reports
    }

    // The wheel's and the pan's reports of a scroll, a positive wheel value up and a positive pan value right, side by
    // side.
    private static func wheels(deltaX: Double, deltaY: Double, _ resolution: WheelResolution) -> [(Int8, Int8)] {
        let wheel = wheelReports(
            units: -units(deltaY, multiplier: resolution.vertical), multiplier: resolution.vertical)
        let pan = wheelReports(
            units: units(deltaX, multiplier: resolution.horizontal), multiplier: resolution.horizontal)
        return (0..<max(wheel.count, pan.count)).map { index in
            (Int8(index < wheel.count ? wheel[index] : 0), Int8(index < pan.count ? pan[index] : 0))
        }
    }

    // Motion of the relative mouse in reports of at most 32767 each way.
    private static func motion(_ delta: Int) -> [Int16] {
        var left = delta
        var steps: [Int16] = []
        while left != 0 {
            let step = left < 0 ? max(left, -32767) : min(left, 32767)
            steps.append(Int16(step))
            left -= step
        }
        return steps
    }

    // MARK: - The window's relative mouse and pinch (ADR-0113)

    // Capture Pointer's motion, buttons and wheel, in at least one report; once the mouse moved the guest's pointer,
    // the tablet's point is no longer where it is.
    func perform(_ report: MouseReport) async throws {
        let buttons = report.buttons.reduce(UInt8(0)) { $0 | Self.bit($1) }
        let wheels = Self.wheels(deltaX: report.wheelX, deltaY: report.wheelY, wheelResolution(ofMouse: true))
        let (xs, ys) = (Self.motion(report.deltaX), Self.motion(report.deltaY))
        for index in 0..<max(1, wheels.count, xs.count, ys.count) {
            try await mouseTurn()
            let wheel = index < wheels.count ? wheels[index] : (0, 0)
            mouse.send(
                Self.mouseReport(
                    buttons: buttons, deltaX: index < xs.count ? xs[index] : 0,
                    deltaY: index < ys.count ? ys[index] : 0,
                    wheel: wheel.0, pan: wheel.1))
        }
        if report.deltaX != 0 || report.deltaY != 0 {
            forgetPointer()
        }
        try await wait(for: mouse, toHoldAtMost: 0)
    }

    // One Control press a pinch; a point the display left behind turns no wheel, and its end still lets Control up.
    func zoom(at point: DisplayPoint, notches: Double, ends: Bool, width: Int, height: Int) async throws {
        let typing = Typing([])
        let wheels = Self.wheels(deltaX: 0, deltaY: notches, wheelResolution(ofMouse: false))
        let fits = point.x >= 0 && point.y >= 0 && point.x < width && point.y < height
        if fits, !wheels.isEmpty {
            let controlIsDown = held.withLock { held in
                [Key.control, .rightControl].contains { Self.modifierBit($0).map { held.modifiers & $0 != 0 } ?? false }
            }
            if !controlIsDown {
                try await down(.control, typing)
                held.withLock { $0.pinchPressedControl = true }
            }
            for wheel in wheels {
                try await report(at: point, width: width, height: height, wheel: wheel.0)
            }
        }
        if ends, held.withLock({ $0.pinchPressedControl }) {
            held.withLock { $0.pinchPressedControl = false }
            try await up(.control, typing)
        }
        try await wait(for: keyboard, toHoldAtMost: 0)
        try await wait(for: tablet, toHoldAtMost: 0)
        guard fits || wheels.isEmpty else {
            throw InputError.pointOutsideDisplay(point, width: width, height: height)
        }
    }

    private func press(_ key: Key, _ typing: Typing) async throws {
        try await down(key, typing)
        typing.pressed += 1
        try await up(key, typing)
    }

    // Each run's modifier keys held around its keys (ADR-0115).
    private func type(_ runs: [KeystrokeRun], _ typing: Typing) async throws {
        for run in runs {
            try await holding(run.modifiers, typing) {
                for key in run.keys {
                    try await press(key, typing)
                }
            }
        }
    }

    // A combination's modifiers are their left-hand keys.
    private static func keys(_ modifiers: Set<KeyModifier>) -> [Key] {
        KeyModifier.allCases.filter(modifiers.contains).map(\.key)
    }

    // Modifier keys go down in the order given and up in reverse. Those already held stay held afterwards. A
    // cancelled task leaves what is down for its canceller to let up; another error lets the keys this pressed up
    // first.
    private func holding(_ modifiers: [Key], _ typing: Typing, _ body: () async throws -> Void) async throws {
        let held = held.withLock { $0.modifiers }
        let added = modifiers.filter { key in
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
        try Self.admit(typing.deadline) {
            sendKeyboard { held in
                if let bit = Self.modifierBit(key) {
                    held.modifiers |= bit
                    // A key's Control takes over the pinch's, which then stays down at the pinch's end.
                    held.pinchPressedControl = held.pinchPressedControl && key != .control
                } else if !held.keys.contains(Self.usage(key)), held.keys.count < 6 {
                    held.keys.append(Self.usage(key))
                }
            }
        }
    }

    // A view's hand-off runs inside its gate, after the device's turn: the `held` change that builds the report and the
    // send that queues it (lock order: the gate, `held`, the device's). Closed or expired, nothing goes.
    private static func admit(_ deadline: InputDeadline?, _ handOff: () throws -> Void) throws {
        guard let deadline else { return try handOff() }
        guard try deadline.admit(handOff) == .delivered else { throw InputError.inputExpired }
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

    private func report(
        at point: DisplayPoint, width: Int, height: Int, wheel: Int8 = 0, pan: Int8 = 0,
        deadline: InputDeadline? = nil
    ) async throws {
        try await tabletTurn()
        try Self.admit(deadline) {
            let report = held.withLock { held in
                held.pointer = point
                return Self.tabletReport(
                    point, width: width, height: height, buttons: held.buttons, wheel: wheel, pan: pan)
            }
            tablet.send(report)
        }
    }

    private func button(
        _ button: MouseButton, isDown: Bool, at point: DisplayPoint, width: Int, height: Int,
        deadline: InputDeadline? = nil
    ) async throws {
        try await tabletTurn()
        try Self.admit(deadline) {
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
    }

    // The guest polls the keyboard, the tablet and the mouse each on its own, so a report on one could overtake an
    // earlier one on another, and a shift-click arrive as shift, shift up, click. A report waits until the guest has
    // taken the other two devices'. The keyboard's then waits for the guest to take its last report and for its slot, a
    // key interval after the last slot and never before now, so that the guest's delays do not add up (ADR-0066). The
    // tablet's and the mouse's wait for room in their queues.
    private func keyboardTurn(_ typing: Typing) async throws {
        try await wait(for: tablet, toHoldAtMost: 0)
        try await wait(for: mouse, toHoldAtMost: 0)
        let started = budgetElapsed()
        defer { typing.waited += budgetElapsed() - started }
        if keyboard.isRead {
            try await waitForTheKeyboard(until: started + (typing.budget - typing.waited))
        } else {
            try await wait(for: keyboard, toHoldAtMost: 0)
        }
        guard keyInterval > .zero else { return }
        let slot = keyboardSlot.withLock { last in
            let now = elapsed()
            let slot = last.map { max($0 + keyInterval, now) } ?? now
            last = slot
            return slot
        }
        try await sleepUntil(slot)
    }

    // A guest that stops taking a keyboard it reads is held or busy, so no memo: a backlog would reach it 1 ms apart.
    private func waitForTheKeyboard(until deadline: Duration) async throws {
        while keyboard.backlog.waiting > 0, budgetElapsed() < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    private func tabletTurn() async throws {
        try await wait(for: keyboard, toHoldAtMost: 0)
        try await wait(for: mouse, toHoldAtMost: 0)
        try await wait(for: tablet, toHoldAtMost: USBHIDDevice.queueLimit - 1)
    }

    private func mouseTurn() async throws {
        try await wait(for: keyboard, toHoldAtMost: 0)
        try await wait(for: tablet, toHoldAtMost: 0)
        try await wait(for: mouse, toHoldAtMost: USBHIDDevice.queueLimit - 1)
    }

    // Progress based: input waits as long as the guest takes reports; a guest that never polls costs one timeout.
    private func wait(for device: USBHIDDevice, toHoldAtMost limit: Int) async throws {
        let id = ObjectIdentifier(device)
        var last = device.backlog
        guard last.waiting > limit, stalls.withLock({ $0[id] }) != last.taken else { return }
        var progress = elapsed()
        var wasWaking = device.isWaking
        while true {
            try await Task.sleep(for: .milliseconds(1))
            let backlog = device.backlog
            guard backlog.waiting > limit else { return }
            let now = elapsed()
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

    // Input report 1 of the tablet and the mouse: the ID, buttons, X and Y, the wheel and the pan; feature report 2
    // holds both multipliers.
    enum PointerReport {
        static let id: UInt8 = 1
        static let multipliers: UInt8 = 2
        static let buttons = 1
        static let x = 2
        static let y = 4
        static let wheel = 6
        static let pan = 7
        static let length = 8

        static func buttons(of report: Data) -> UInt8 {
            report.count == length ? report[report.startIndex + buttons] : 0
        }
    }

    // Buttons, absolute X and Y from 0 to 32767 at the centre of the pixel, the wheel and the horizontal pan.
    static func tabletReport(
        _ point: DisplayPoint, width: Int, height: Int, buttons: UInt8, wheel: Int8 = 0, pan: Int8 = 0
    ) -> Data {
        let x = UInt16(((Double(point.x) + 0.5) / Double(width) * 32767).rounded())
        let y = UInt16(((Double(point.y) + 0.5) / Double(height) * 32767).rounded())
        return pointerReport(buttons: buttons, x: x, y: y, wheel: wheel, pan: pan)
    }

    // Buttons, relative X and Y, the wheel and the pan.
    static func mouseReport(buttons: UInt8, deltaX: Int16 = 0, deltaY: Int16 = 0, wheel: Int8 = 0, pan: Int8 = 0)
        -> Data
    {
        pointerReport(
            buttons: buttons, x: UInt16(bitPattern: deltaX), y: UInt16(bitPattern: deltaY), wheel: wheel, pan: pan)
    }

    private static func pointerReport(buttons: UInt8, x: UInt16, y: UInt16, wheel: Int8, pan: Int8) -> Data {
        var report = Data(count: PointerReport.length)
        report[0] = PointerReport.id
        report[PointerReport.buttons] = buttons
        report[PointerReport.x] = UInt8(x & 0xFF)
        report[PointerReport.x + 1] = UInt8(x >> 8)
        report[PointerReport.y] = UInt8(y & 0xFF)
        report[PointerReport.y + 1] = UInt8(y >> 8)
        report[PointerReport.wheel] = UInt8(bitPattern: wheel)
        report[PointerReport.pan] = UInt8(bitPattern: pan)
        return report
    }

    // A tablet report where it was, with no button down and the wheel and pan still.
    static func withNothingDown(_ report: Data) -> Data? {
        guard report.count == PointerReport.length else { return nil }
        var report = report
        report[report.startIndex] = PointerReport.id
        for index in [PointerReport.buttons, PointerReport.wheel, PointerReport.pan] {
            report[report.startIndex + index] = 0
        }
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
    // horizontal pan, each with a Resolution Multiplier in Microsoft's Enhanced Wheel Support shape (ADR-0113).
    static let tablet = Self(
        id: DeviceIdentifiers.tablet, name: "OSMates USB Tablet", serial: "2", subclass: 0, bootProtocol: 0,
        reportDescriptor: [
            0x05, 0x01, 0x09, 0x02, 0xA1, 0x01, 0x09, 0x01, 0xA1, 0x00, 0x85, 0x01,
            0x05, 0x09, 0x19, 0x01, 0x29, 0x05, 0x15, 0x00, 0x25, 0x01, 0x95, 0x05, 0x75, 0x01, 0x81, 0x02,
            0x95, 0x01, 0x75, 0x03, 0x81, 0x01,
            0x05, 0x01, 0x09, 0x30, 0x09, 0x31, 0x15, 0x00, 0x26, 0xFF, 0x7F, 0x35, 0x00, 0x46, 0xFF, 0x7F,
            0x75, 0x10, 0x95, 0x02, 0x81, 0x02,
        ] + wheels + [0xC0, 0xC0],
        reportLength: USBInput.PointerReport.length, inputReportID: USBInput.PointerReport.id, features: wholeDetents,
        relativeBytes: [USBInput.PointerReport.wheel, USBInput.PointerReport.pan])

    // A relative pointer: the tablet's buttons, X and Y from -32767 to 32767 and the same wheels.
    static let mouse = Self(
        id: DeviceIdentifiers.mouse, name: "OSMates USB Mouse", serial: "3", subclass: 0, bootProtocol: 0,
        reportDescriptor: [
            0x05, 0x01, 0x09, 0x02, 0xA1, 0x01, 0x09, 0x01, 0xA1, 0x00, 0x85, 0x01,
            0x05, 0x09, 0x19, 0x01, 0x29, 0x05, 0x15, 0x00, 0x25, 0x01, 0x95, 0x05, 0x75, 0x01, 0x81, 0x02,
            0x95, 0x01, 0x75, 0x03, 0x81, 0x01,
            0x05, 0x01, 0x09, 0x30, 0x09, 0x31, 0x16, 0x01, 0x80, 0x26, 0xFF, 0x7F, 0x75, 0x10, 0x95, 0x02,
            0x81, 0x06,
        ] + wheels + [0xC0, 0xC0],
        reportLength: USBInput.PointerReport.length, inputReportID: USBInput.PointerReport.id, features: wholeDetents,
        relativeBytes: IndexSet(USBInput.PointerReport.x..<USBInput.PointerReport.length))

    // Both multipliers at 0 after power-on and every reset, as Microsoft asks devices to ship: the guest's driver sets
    // the finer unit.
    private static let wholeDetents = [
        USBInput.PointerReport.multipliers: Data([USBInput.PointerReport.multipliers, 0])
    ]

    // Wheel and AC Pan, each in a logical collection with its Resolution Multiplier: 2 bits of feature report 2,
    // logical 0 to 1, physical 1 to 120, the pan's followed by 4 bits of padding. Physical goes back to 0 after each.
    // At 1 a unit is 1/120 of a detent, Windows' WHEEL_DELTA and Linux's REL_WHEEL_HI_RES unit.
    private static let wheels: [UInt8] = [
        0xA1, 0x02, 0x85, 0x02, 0x09, 0x48, 0x15, 0x00, 0x25, 0x01, 0x35, 0x01, 0x45, 0x78, 0x75, 0x02, 0x95, 0x01,
        0xB1, 0x02,
        0x85, 0x01, 0x09, 0x38, 0x35, 0x00, 0x45, 0x00, 0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x01, 0x81, 0x06,
        0xC0,
        0xA1, 0x02, 0x85, 0x02, 0x09, 0x48, 0x15, 0x00, 0x25, 0x01, 0x35, 0x01, 0x45, 0x78, 0x75, 0x02, 0x95, 0x01,
        0xB1, 0x02, 0x35, 0x00, 0x45, 0x00, 0x75, 0x04, 0xB1, 0x01,
        0x85, 0x01, 0x05, 0x0C, 0x0A, 0x38, 0x02, 0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x01, 0x81, 0x06,
        0xC0,
    ]
}
