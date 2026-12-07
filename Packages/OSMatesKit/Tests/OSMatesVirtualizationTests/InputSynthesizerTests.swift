import AppKit
import IOKit.hidsystem
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing
import Virtualization

@testable import OSMatesVirtualization

// Agents' input on Virtualization.framework's devices: the ANSI codes of the keys' places, what the USB keyboard
// drops refused, the person's held modifiers in every event (ADR-0054), and scrolls as wheel events of the window at
// their point in each pointing device's lines (ADR-0067).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct InputSynthesizerTests {
    let record = InputRecord()
    let state = InputState()
    let window: NSWindow
    let view: RecordingView

    // Never ordered in; a window that is not deferred has its number.
    init() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered,
            defer: false)
        view = RecordingView(record)
        window.contentView = view
    }

    func synthesizer(
        _ keyboard: FrameworkKeyboard = .usb, _ pointer: FrameworkPointer = .usb, deadline: InputDeadline? = nil,
        state: InputState? = nil
    ) -> InputSynthesizer {
        InputSynthesizer(
            view: view, display: DisplaySpec(width: 100, height: 100), state: state ?? self.state, keyboard: keyboard,
            pointer: pointer, deadline: deadline)
    }

    // Input whose turns, handovers and record count a clock the test moves.
    func paced(by clock: ManualClock, _ keyboard: FrameworkKeyboard = .usb) -> (InputSynthesizer, InputState) {
        record.time(on: clock)
        let state = InputState(clock: clock)
        return (synthesizer(keyboard, state: state), state)
    }

    @Test func theNewKeysUseTheANSIConvention() async throws {
        try await synthesizer().perform([.press(Keystroke(.intlBackslash)), .press(Keystroke(.grave))])
        try await synthesizer(.mac).perform([.press(Keystroke(.intlYen))])
        #expect(record.names == ["down 10 0", "up 10", "down 50 0", "up 50", "down 93 0", "up 93"])
    }

    // ADR-0066: the keyboard's pace, Shift held across a run, the first change at once.
    @Test func keepsTheKeyboardPace() async throws {
        let clock = ManualClock()
        let (typist, _) = paced(by: clock)
        let started = record.now()
        try await InputRecord.driving(clock) { try await typist.perform([.type("aBC")]) }

        let (a, b, c) = (MacKeyCodes.code(of: .a)!, MacKeyCodes.code(of: .b)!, MacKeyCodes.code(of: .c)!)
        let shift = MacKeyCodes.code(of: .shift)!
        let shifted = NSEvent.ModifierFlags.shift.rawValue | UInt(NX_DEVICELSHIFTKEYMASK)
        #expect(
            record.names == [
                "down \(a) 0", "up \(a)", "flags \(shift) \(shifted)", "down \(b) \(shifted)", "up \(b)",
                "down \(c) \(shifted)", "up \(c)", "flags \(shift) 0",
            ])
        #expect(record.entries[0].1 - started < InputAction.keyInterval)
        #expect(record.keepsTheKeyboardPace, "\(record.entries.map(\.1))")
    }

    // A view that takes 4 ms over each key event: the changes keep their turns, so its time does not add up.
    @Test func theViewsTimeDoesNotAddUp() async throws {
        let clock = ManualClock()
        let (typist, _) = paced(by: clock)
        view.keyEventTime = (clock, .milliseconds(4))

        try await InputRecord.driving(clock) { try await typist.perform([.type("abcdefghijklmno")]) }

        try #require(record.entries.count == 30)
        // Counted from each change, every gap would be 14 ms.
        let gaps = (1..<30).map(record.gap(before:)).sorted()
        #expect(gaps[14] < .milliseconds(12), "\(gaps)")
        #expect(record.keepsTheKeyboardPace, "\(record.entries.map(\.1))")
    }

    // On the real clock, whose waits only lengthen the gaps it checks.
    @Test func anAgentWaitsForThePersonsLastKey() async throws {
        let person = PersonInput(view: view, state: state, passesEvents: false) { _ in }
        let before = record.now()
        _ = person.deliver([.key(.down(.a), nil)], then: nil)
        try await record.until(1)

        try await synthesizer().perform([.press(Keystroke(.b))])

        #expect(record.entries.count == 3)
        #expect(record.entries[1].1 - before >= InputAction.keyInterval)
        #expect(record.keepsTheKeyboardPace, "\(record.entries.map(\.1))")
    }

    // The person's keys and an agent's text in the same turn of the main actor take turns a key interval apart, and
    // each change a run-loop turn of its own.
    @Test func aPersonAndAnAgentStartingInOneTurnStayAPaceApart() async throws {
        let clock = ManualClock()
        let (typist, state) = paced(by: clock)
        let person = PersonInput(view: view, state: state, passesEvents: false) { _ in }
        _ = person.deliver([.key(.down(.c), nil), .key(.up(.c), nil)], then: nil)
        let agent = Task { try await typist.perform([.type("ab")]) }

        try await InputRecord.drive(clock) { record.entries.count == 6 }
        try await agent.value
        let instants = record.entries.map(\.1)
        #expect(zip(instants, instants.dropFirst()).allSatisfy { $1 - $0 >= InputState.leastGap }, "\(instants)")
        #expect(instants[5] - instants[0] >= InputAction.keyInterval * 4, "\(instants)")
    }

    // A cancelled task stops at the next change and keeps what it holds down, for its canceller to let up.
    @Test func typingStopsAtTheNextKeyChangeWhenCancelled() async throws {
        let clock = ManualClock()
        let (typist, state) = paced(by: clock)
        let typing = Task { try await typist.perform([.type("ABCDEFGHIJ")]) }
        try await InputRecord.drive(clock) { record.entries.count == 3 }
        try await eventually { clock.sleepers == 1 }

        typing.cancel()
        let result = await typing.result
        let sent = record.entries.count

        guard case .failure(let error) = result, error is CancellationError else {
            Issue.record("typing ended with \(result)")
            return
        }
        #expect(sent > 0 && sent < 22 && record.entries.count == sent, "\(record.names)")
        #expect(state.combinedFlags.contains(.shift), "Shift stays down for the canceller to let up")
    }

    // Text mapped on a macOS guest's layout reaches the Mac keyboard as runs, held as a US run's Shift is (ADR-0125).
    @Test func keystrokesSendWhatTheirTypeRunsSend() async throws {
        let typist = synthesizer(.mac)
        try await typist.perform([.type("aB")])
        let typed = record.names
        record.entries = []

        try await typist.perform([
            .keystrokes([KeystrokeRun(keys: [.a]), KeystrokeRun(modifiers: [.shift], keys: [.b])])
        ])
        #expect(record.names == typed)
        record.entries = []

        try await typist.perform([
            .keystrokes([KeystrokeRun(modifiers: [.option], keys: [.e]), KeystrokeRun(keys: [.e])])
        ])
        let (e, option) = (MacKeyCodes.code(of: .e)!, MacKeyCodes.code(of: .option)!)
        let held = InputSynthesizer.flags(.option).rawValue
        #expect(
            record.names == [
                "flags \(option) \(held)", "down \(e) \(held)", "up \(e)", "flags \(option) 0", "down \(e) 0",
                "up \(e)",
            ])
        #expect(record.keepsTheKeyboardPace, "\(record.entries.map(\.1))")
    }

    // A run presses only the modifiers nobody holds and lets up only those: the agent's own Shift and the person's
    // Control stay down (ADR-0054).
    @Test func aKeystrokesRunLeavesModifiersItDidNotPress() async throws {
        state.personModifiers = [.control]
        let typist = synthesizer(.mac)
        try await typist.perform([.keyDown(.shift)])
        record.entries = []

        try await typist.perform([.keystrokes([KeystrokeRun(modifiers: [.shift, .option], keys: [.a])])])

        let (a, option) = (MacKeyCodes.code(of: .a)!, MacKeyCodes.code(of: .option)!)
        let kept = InputSynthesizer.flags(.control).union(InputSynthesizer.flags(.shift)).rawValue
        let all = kept | InputSynthesizer.flags(.option).rawValue
        #expect(record.names == ["flags \(option) \(all)", "down \(a) \(all)", "up \(a)", "flags \(option) \(kept)"])
        #expect(state.combinedFlags.contains(.shift) && state.combinedFlags.contains(.control))
    }

    // A cancelled run stops at the next change and leaves its Option down for the canceller, whose release lets it up
    // and leaves the person's Control (ADR-0085).
    @Test func aCancelledKeystrokesRunLeavesItsModifierForTheCanceller() async throws {
        let clock = ManualClock()
        let (typist, state) = paced(by: clock, .mac)
        state.personModifiers = [.control]
        let run = KeystrokeRun(modifiers: [.option], keys: [.a, .b, .c, .d, .e, .f, .g, .h, .i, .j])
        let typing = Task { try await typist.perform([.keystrokes([run])]) }
        try await InputRecord.drive(clock) { record.entries.count == 3 }
        try await eventually { clock.sleepers == 1 }

        typing.cancel()
        let result = await typing.result
        guard case .failure(let error) = result, error is CancellationError else {
            Issue.record("the run ended with \(result)")
            return
        }
        let sent = record.entries.count
        #expect(sent > 0 && sent < run.keyChanges, "\(record.names)")
        #expect(state.combinedFlags.contains(.option), "Option stays down for the canceller to let up")

        try await InputRecord.driving(clock) { await typist.releaseHeld() }
        let control = InputSynthesizer.flags(.control).rawValue
        #expect(record.names.last == "flags \(MacKeyCodes.code(of: .option)!) \(control)", "\(record.names)")
        #expect(!state.combinedFlags.contains(.option) && state.combinedFlags.contains(.control))
    }

    // ADR-0074 point 13: a stop during the wait for the keyboard sends nothing.
    @Test func aKeyStoppedInTheHandoverIsNeverSent() async throws {
        let clock = ManualClock()
        let (agent, state) = paced(by: clock)
        try await agent.perform([.click(at: DisplayPoint(x: 5, y: 5), button: .left, count: 1, modifiers: [])])
        let clicked = record.entries.count
        #expect(state.device == .pointer)

        let stopped = Task { try await agent.perform([.keyDown(.control)]) }
        try await eventually { clock.sleepers == 1 }
        stopped.cancel()
        let result = await stopped.result

        guard case .failure(let error) = result, error is CancellationError else {
            Issue.record("the key ended with \(result)")
            return
        }
        #expect(record.entries.count == clicked, "\(record.names)")
        #expect(state.device == .pointer)

        let started = record.now()
        try await InputRecord.driving(clock) { try await agent.perform([.keyDown(.control)]) }
        let sent = try #require(record.entries.last)
        #expect(sent.0.hasPrefix("flags \(MacKeyCodes.code(of: .control)!)"), "\(record.names)")
        #expect(sent.1 - started >= InputSynthesizer.handoverInterval)
        #expect(state.device == .keyboard)
    }

    // Seen on this Mac: Help, the context menu key and the JIS keys reach no Linux guest through the USB keyboard.
    @Test(arguments: [Key.intlYen, .intlRo, .keypadComma, .lang1, .lang2, .insert, .menu])
    func theUSBKeyboardRefusesTheKeysItDrops(key: Key) async {
        await #expect(throws: InputError.unsupportedKey(key)) { try await synthesizer().perform([.keyDown(key)]) }
        #expect(record.entries.isEmpty)
    }

    // Shift+Insert, a Linux paste, would leave Shift down in the guest, and in every key the person types after.
    @Test func aRefusedChordLeavesNothingDown() async {
        await #expect(throws: InputError.unsupportedKey(.insert)) {
            try await synthesizer().perform([.press(Keystroke(.insert, modifiers: [.shift]))])
        }
        await #expect(throws: InputError.unsupportedKey(.intlYen)) {
            try await synthesizer().perform([.keyDown(.shift), .keyDown(.intlYen)])
        }
        #expect(record.entries.isEmpty)
        #expect(!state.combinedFlags.contains(.shift))
    }

    @Test(arguments: [Key.kanaMode, .convert, .nonConvert, .printScreen])
    func kanaModeConvertAndNonConvertAreRefused(key: Key) async {
        await #expect(throws: InputError.unsupportedKey(key)) { try await synthesizer(.mac).perform([.keyDown(key)]) }
    }

    @Test func personHeldControlRidesOnAnAgentsClick() async throws {
        state.personModifiers = [.control]
        try await synthesizer().perform([
            .click(at: DisplayPoint(x: 5, y: 5), button: .left, count: 1, modifiers: [.shift])
        ])
        let control = NSEvent.ModifierFlags.control.rawValue | UInt(NX_DEVICELCTLKEYMASK)
        let shift = NSEvent.ModifierFlags.shift.rawValue | UInt(NX_DEVICELSHIFTKEYMASK)
        #expect(record.names.first == "flags \(MacKeyCodes.code(of: .shift)!) \(control | shift)")
        #expect(record.names.contains("click \(control | shift)"))
        #expect(record.names.last == "flags \(MacKeyCodes.code(of: .shift)!) \(control)", "Shift up, Control kept")
    }

    // A Mac wheel's detent, wherever the Mac's pointer is.
    @Test func aScrollIsAWheelEventOfTheWindowAtItsPoint() async throws {
        try await synthesizer(.mac, .trackpad).perform([
            .scroll(at: DisplayPoint(x: 25, y: 75), deltaX: -2, deltaY: 3, modifiers: [])
        ])
        #expect(record.names == ["move", "scroll 3 -2 0 false 0 0 0"])
        let scroll = try #require(record.scrolls.first)
        #expect(window.windowNumber > 0)
        #expect(scroll.windowNumber == window.windowNumber)
        #expect(scroll.locationInWindow == NSPoint(x: 25.5, y: 24.5), "the centre of the pixel")
        #expect(try Self.wheel(scroll) == Self.wheel(Self.plainWheel(vertical: 3, horizontal: -2)))
    }

    @Test func aLinuxScrollKeepsItsLines() async throws {
        try await synthesizer().perform([
            .scroll(at: DisplayPoint(x: 25, y: 75), deltaX: -1, deltaY: 2, modifiers: [])
        ])
        #expect(record.names == ["move", "scroll -24 -12 0 false 0 0 0"])
        let scroll = try #require(record.scrolls.first)
        #expect(scroll.windowNumber == window.windowNumber)
        #expect(scroll.locationInWindow == NSPoint(x: 25.5, y: 24.5))
        #expect(try Self.wheel(scroll) == Self.wheel(Self.plainWheel(vertical: -24, horizontal: -12)))
    }

    // 1000 notches are 12000 lines, which one USB report and Linux's sum wrap.
    @Test func aLinuxScrollOfTheMostNotchesGoesInWheelsItsReportHolds() async throws {
        try await synthesizer().perform([
            .scroll(at: DisplayPoint(x: 25, y: 75), deltaX: 0, deltaY: 1000, modifiers: [])
        ])
        let wheels = Array(repeating: "scroll -3264 0 0 false 0 0 0", count: 3) + ["scroll -2208 0 0 false 0 0 0"]
        #expect(record.names == ["move"] + wheels)
        #expect(record.scrolls.allSatisfy { $0.windowNumber == window.windowNumber })
    }

    // AppKit turns a wheel held with Shift sideways, as it does a Mac mouse's.
    @Test func aScrollCarriesTheHeldModifiers() async throws {
        state.personModifiers = [.control]
        try await synthesizer(.mac, .trackpad).perform([
            .scroll(at: DisplayPoint(x: 5, y: 5), deltaX: 0, deltaY: 1, modifiers: [.shift])
        ])
        let control = NSEvent.ModifierFlags.control.rawValue | UInt(NX_DEVICELCTLKEYMASK)
        let shift = NSEvent.ModifierFlags.shift.rawValue | UInt(NX_DEVICELSHIFTKEYMASK)
        let code = MacKeyCodes.code(of: .shift)!
        #expect(
            record.names == [
                "flags \(code) \(control | shift)", "move", "scroll 0 1 0 false 0 0 \(control | shift)",
                "flags \(code) \(control)",
            ])
    }

    // A view's input: each press, move and scroll is sent only inside the view's gate, and a release goes unchecked
    // (ADR-0174 point 12).
    @Test func aClosedGateSendsNoPressMoveOrScrollAndAReleaseStillGoes() async throws {
        let gate = ViewInputGate()
        let viewer = synthesizer(deadline: gate.deadline(after: gate.mark))
        gate.close()
        let point = DisplayPoint(x: 5, y: 5)

        for action: InputAction in [
            .buttonDown(.left, at: point), .move(to: point), .keyDown(.a),
            .scroll(at: point, deltaX: 0, deltaY: 1, modifiers: []),
        ] {
            await #expect(throws: InputError.inputExpired, "\(action)") { try await viewer.perform([action]) }
        }
        #expect(record.entries.isEmpty, "\(record.names)")
        #expect(state.buttons.isEmpty && state.keys.isEmpty)

        try await viewer.perform([.buttonUp(.left, at: point), .keyUp(.a)])
        #expect(record.names == ["move", "release 0", "up \(MacKeyCodes.code(of: .a)!)"])
    }

    @Test func anItemPastItsDeadlineLeavesNothingDown() async throws {
        let gate = ViewInputGate(opened: .now - .seconds(20))
        let viewer = synthesizer(deadline: gate.deadline(after: 0))

        await #expect(throws: InputError.inputExpired) {
            try await viewer.perform([.keystrokes([KeystrokeRun(modifiers: [.shift], keys: [.a])])])
        }

        #expect(record.entries.isEmpty, "\(record.names)")
        #expect(!state.combinedFlags.contains(.shift) && state.keys.isEmpty)
    }

    @Test func anOpenGateSendsWithinTheDeadline() async throws {
        let gate = ViewInputGate()
        let point = DisplayPoint(x: 5, y: 5)

        try await synthesizer(deadline: gate.deadline(after: gate.mark)).perform([
            .move(to: point), .buttonDown(.left, at: point),
        ])

        #expect(record.names == ["move", "move", "click 0"])
        #expect(state.buttons == [.left])
    }

    // The deltas of each axis in lines, fixed point and points, whether it is continuous, and what AppKit reads.
    static func wheel(_ event: NSEvent) -> [Double] {
        let integers: [CGEventField] = [
            .scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2, .scrollWheelEventPointDeltaAxis1,
            .scrollWheelEventPointDeltaAxis2, .scrollWheelEventIsContinuous,
        ]
        let fixedPoint: [CGEventField] = [.scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2]
        return integers.map { Double(event.cgEvent?.getIntegerValueField($0) ?? -1) }
            + fixedPoint.map { event.cgEvent?.getDoubleValueField($0) ?? -1 }
            + [event.deltaX, event.deltaY, event.scrollingDeltaX, event.scrollingDeltaY]
    }

    // A Mac wheel's line event, with no window and no modifiers.
    static func plainWheel(vertical: Int32, horizontal: Int32) throws -> NSEvent {
        let wheel = try #require(
            CGEvent(
                scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: vertical, wheel2: horizontal,
                wheel3: 0))
        wheel.flags = []
        return try #require(NSEvent(cgEvent: wheel))
    }
}

// The devices of the configurations `VirtualMachineConfigurationBuilder` makes for macOS and for Linux (ADR-0067).
@Suite struct FrameworkDevicesTests {
    @Test func aMacOSMachineHasTheMacKeyboardAndTrackpad() {
        #expect(FrameworkKeyboard([VZMacKeyboardConfiguration()]) == .mac)
        #expect(FrameworkPointer([VZMacTrackpadConfiguration()]) == .trackpad)
    }

    @Test func otherMachinesHaveUSBDevices() {
        #expect(FrameworkKeyboard([VZUSBKeyboardConfiguration()]) == .usb)
        #expect(FrameworkPointer([VZUSBScreenCoordinatePointingDeviceConfiguration()]) == .usb)
        #expect(FrameworkKeyboard([]) == .usb)
        #expect(FrameworkPointer([]) == .usb)
    }
}

// The lines of a wheel notch: 12 for a Linux guest's USB pointer, as the guest counts them, and one for a macOS
// guest's trackpad, as a Mac's wheel turns (ADR-0067).
@Suite struct FrameworkPointerTests {
    @Test(arguments: [(2.0, -24), (-1, 12), (0.5, -6), (0.01, -1), (0.35, -5)] as [(Double, Int32)])
    func aUSBPointerTurnsTwelveLinesANotch(notches: Double, lines: Int32) {
        #expect(FrameworkPointer.usb.lines(deltaX: 0, deltaY: notches) == (lines, 0))
        #expect(FrameworkPointer.usb.lines(deltaX: notches, deltaY: 0) == (0, -lines))
    }

    // With natural scrolling a positive line scrolls a macOS guest down and right.
    @Test(
        arguments: [
            (3.0, 3), (-3, -3), (0.5, 1), (-0.01, -1), (2.0000001, 2), (1.25, 2), (-1.5, -2), (1000, 1000),
        ] as [(Double, Int32)])
    func theMacTrackpadTurnsALineANotch(notches: Double, lines: Int32) {
        #expect(FrameworkPointer.trackpad.lines(deltaX: 0, deltaY: notches) == (lines, 0))
        #expect(FrameworkPointer.trackpad.lines(deltaX: notches, deltaY: 0) == (0, lines))
    }

    @Test(
        arguments: [(1.0 / 3 * 12, 4), (4.0000009, 4), (4.000002, 5), (-0.000001, 0), (-0.1, -1), (0, 0)]
            as [(Double, Int32)])
    func aPartOfALineIsALine(lines: Double, whole: Int32) {
        #expect(FrameworkPointer.wholeLines(lines) == whole)
    }

    // Linux sums a wheel in 16 bits with up to 119 units a notch left, so a wheel has at most 3264 lines, 272 notches.
    @Test func aUSBScrollGoesInWheelsItsReportHolds() {
        #expect(
            Self.wheels(.usb, -1000, 1000) == [[-3264, -3264], [-3264, -3264], [-3264, -3264], [-2208, -2208]])
        #expect(Self.wheels(.usb, 1, 1000) == [[-3264, 12], [-3264, 0], [-3264, 0], [-2208, 0]])
        #expect(Self.wheels(.usb, 0, 272) == [[-3264, 0]])
        #expect(Self.wheels(.usb, 0, 273) == [[-3264, 0], [-12, 0]])
        #expect(Self.wheels(.usb, 0.5, 0) == [[0, 6]])
    }

    @Test func theMacTrackpadTakesTheMostNotchesInOneWheel() {
        #expect(Self.wheels(.trackpad, 1000, -1000) == [[-1000, 1000]])
    }

    static func wheels(_ pointer: FrameworkPointer, _ deltaX: Double, _ deltaY: Double) -> [[Int32]] {
        pointer.wheels(deltaX: deltaX, deltaY: deltaY).map { [$0.vertical, $0.horizontal] }
    }
}
