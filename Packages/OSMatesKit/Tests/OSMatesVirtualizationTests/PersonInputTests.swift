import AppKit
import IOKit.hidsystem
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesVirtualization

// What the view and AppKit got, in order, and when on the clock the input counts.
@MainActor
final class InputRecord {
    var entries: [(String, Duration)] = []
    // The keyboard type of each key-down and key-up.
    var keyboardTypes: [Int64] = []
    var scrolls: [NSEvent] = []
    private(set) var now: () -> Duration = { .zero }

    init() {
        time(on: ContinuousClock())
    }

    var names: [String] { entries.map(\.0) }

    func time<C: Clock<Duration>>(on clock: C) {
        let start = clock.now
        now = { start.duration(to: clock.now) }
    }

    func add(_ name: String) {
        entries.append((name, now()))
    }

    func gap(before index: Int) -> Duration {
        entries[index].1 - entries[index - 1].1
    }

    // Each change of the keyboard in a run-loop turn of its own, and a key interval after the one two before it,
    // however late the one between (ADR-0066).
    var keepsTheKeyboardPace: Bool {
        let instants = entries.map(\.1)
        return zip(instants, instants.dropFirst()).allSatisfy { $1 - $0 >= InputState.leastGap }
            && zip(instants, instants.dropFirst(2)).allSatisfy { $1 - $0 >= InputAction.keyInterval }
    }

    func until(_ count: Int) async throws {
        for _ in 0..<500 where entries.count < count {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(entries.count == count, "\(names)")
    }

    // Moves the clock a millisecond at a time while the input waits on it, until `done`.
    static func drive(_ clock: ManualClock, until done: () -> Bool) async throws {
        while !done() {
            try await eventually(every: .milliseconds(1)) { done() || clock.sleepers > 0 }
            if !done() {
                clock.advance(by: .milliseconds(1))
            }
        }
    }

    // `body` to its end, the clock moved as `drive` moves it.
    static func driving(_ clock: ManualClock, _ body: @escaping @MainActor () async throws -> Void) async throws {
        let ended = Locked(false)
        let task = Task { @MainActor in
            defer { ended.withLock { $0 = true } }
            try await body()
        }
        try await drive(clock) { ended.value }
        try await task.value
    }
}

final class RecordingView: NSView {
    let record: InputRecord
    // How long the view takes over each key event, as a busy main thread does, on the clock the input counts.
    var keyEventTime: (clock: ManualClock, time: Duration)?

    init(_ record: InputRecord) {
        self.record = record
        super.init(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func keyDown(with event: NSEvent) {
        record.keyboardTypes.append(event.cgEvent?.getIntegerValueField(.keyboardEventKeyboardType) ?? -1)
        add("down \(event.keyCode) \(event.modifierFlags.rawValue & Self.shown)")
    }

    override func keyUp(with event: NSEvent) {
        record.keyboardTypes.append(event.cgEvent?.getIntegerValueField(.keyboardEventKeyboardType) ?? -1)
        add("up \(event.keyCode)")
    }

    override func flagsChanged(with event: NSEvent) {
        add("flags \(event.keyCode) \(event.modifierFlags.rawValue & Self.shown)")
    }

    private func add(_ name: String) {
        record.add(name)
        if let keyEventTime {
            keyEventTime.clock.advance(by: keyEventTime.time)
        }
    }

    override func mouseDown(with event: NSEvent) {
        record.add("click \(event.modifierFlags.rawValue & Self.shown)")
    }

    override func mouseUp(with event: NSEvent) {
        record.add("release \(event.buttonNumber)")
    }

    override func rightMouseDown(with event: NSEvent) {
        record.add("click \(event.modifierFlags.rawValue & Self.shown)")
    }

    override func rightMouseUp(with event: NSEvent) {
        record.add("release \(event.buttonNumber)")
    }

    override func mouseMoved(with event: NSEvent) {
        record.add("move")
    }

    // The vertical and horizontal lines, whether it is continuous and precise, its phase and momentum phase, and its
    // flags.
    override func scrollWheel(with event: NSEvent) {
        record.scrolls.append(event)
        let fields = [
            CGEventField.scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2, .scrollWheelEventIsContinuous,
        ].map { String(event.cgEvent?.getIntegerValueField($0) ?? -1) }
        let phases = [CGEventField.scrollWheelEventScrollPhase, .scrollWheelEventMomentumPhase].map {
            String(event.cgEvent?.getIntegerValueField($0) ?? -1)
        }
        let flags = event.modifierFlags.rawValue & Self.shown
        record.add(
            (["scroll"] + fields + ["\(event.hasPreciseScrollingDeltas)"] + phases + ["\(flags)"]).joined(
                separator: " "))
    }

    // The independent and device-dependent flags of Shift, Control, Option and Command.
    static let shown =
        NSEvent.ModifierFlags.shift.rawValue | NSEvent.ModifierFlags.command.rawValue
        | NSEvent.ModifierFlags.control.rawValue | NSEvent.ModifierFlags.option.rawValue
        | UInt(
            NX_DEVICELSHIFTKEYMASK | NX_DEVICERSHIFTKEYMASK | NX_DEVICELCMDKEYMASK | NX_DEVICELCTLKEYMASK
                | NX_DEVICELALTKEYMASK | NX_DEVICERALTKEYMASK)
}

// The person's input reaches the framework's view in order, paced as the view needs (ADR-0048), as the person's own
// events for a macOS guest and as events made from the router's transitions for another (ADR-0054).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct PersonInputTests {
    let record = InputRecord()
    let state = InputState()

    func input(passesEvents: Bool = true) -> PersonInput {
        let record = record
        return PersonInput(view: RecordingView(record), state: state, passesEvents: passesEvents) { event in
            record.add("posted \(event.type.rawValue)")
        }
    }

    static func key(_ type: NSEvent.EventType, _ key: Key, flags: NSEvent.ModifierFlags = []) -> NSEvent {
        Self.key(type, code: MacKeyCodes.code(of: key) ?? 0, flags: flags)
    }

    static func key(_ type: NSEvent.EventType, code: UInt16, flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: flags, timestamp: 1, windowNumber: 0, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
    }

    static func button(_ type: NSEvent.EventType, at timestamp: TimeInterval) -> NSEvent {
        NSEvent.mouseEvent(
            with: type, location: .zero, modifierFlags: [], timestamp: timestamp, windowNumber: 0, context: nil,
            eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
    }

    static let a = MacKeyCodes.code(of: .a)!
    static let shift = MacKeyCodes.code(of: .shift)!
    static let rightShift = MacKeyCodes.code(of: .rightShift)!
    static let control = MacKeyCodes.code(of: .control)!
    static let down = NSEvent.EventType.leftMouseDown.rawValue
    static let up = NSEvent.EventType.leftMouseUp.rawValue
    static let shiftFlags = NSEvent.ModifierFlags.shift.rawValue | UInt(NX_DEVICELSHIFTKEYMASK)
    static let controlFlags = NSEvent.ModifierFlags.control.rawValue | UInt(NX_DEVICELCTLKEYMASK)

    @Test func goesAtOnceWhenNothingWaits() {
        let input = input()
        let click = Self.button(.leftMouseDown, at: 1)
        #expect(input.deliver([], then: click) === click)
        #expect(input.passes(Self.button(.leftMouseUp, at: 2)) != nil)
        #expect(record.entries.isEmpty)
    }

    @Test func keysGoInOrderOnePerTurn() async throws {
        _ = input().deliver(
            [
                .key(.down(.a), Self.key(.keyDown, .a)), .key(.up(.a), Self.key(.keyUp, .a)),
                .key(.down(.b), Self.key(.keyDown, .b)),
            ], then: nil)

        try await record.until(3)
        #expect(record.names == ["down \(Self.a) 0", "up \(Self.a)", "down \(MacKeyCodes.code(of: .b)!) 0"])
        #expect(record.keepsTheKeyboardPace, "\(record.entries.map(\.1))")
    }

    // A click that follows a held-back Command waits for the handover, and its release stays behind it.
    @Test func aButtonAfterAKeyWaitsForTheHandover() async throws {
        let input = input()
        let click = Self.button(.leftMouseDown, at: 1)
        let release = Self.button(.leftMouseUp, at: 2)

        #expect(
            input.deliver([.key(.down(.command), Self.key(.flagsChanged, .command, flags: .command))], then: click)
                == nil)
        #expect(input.passes(release) == nil)

        try await record.until(3)
        #expect(Array(record.names.dropFirst()) == ["posted \(Self.down)", "posted \(Self.up)"])
        #expect(record.gap(before: 1) >= InputSynthesizer.handoverInterval)
        #expect(input.isRedelivered(click) && input.isRedelivered(release))
        #expect(!input.isRedelivered(click), "once")
    }

    @Test func aKeyAfterAButtonWaitsForTheHandover() async throws {
        let input = input()
        _ = input.deliver([.key(.down(.a), Self.key(.keyDown, .a))], then: Self.button(.leftMouseDown, at: 1))
        try await record.until(2)

        _ = input.deliver([.key(.up(.a), Self.key(.keyUp, .a))], then: nil)

        try await record.until(3)
        #expect(record.gap(before: 2) >= InputSynthesizer.handoverInterval)
    }

    // The view ignores a press without its key's device-dependent flag, which hardware events carry.
    @Test func givesAModifierItsDeviceFlag() async throws {
        _ = input().deliver([.key(.down(.shift), Self.key(.flagsChanged, .shift, flags: .shift))], then: nil)

        try await record.until(1)
        #expect(record.names == ["flags \(Self.shift) \(Self.shiftFlags)"])
    }

    @Test func keepsTheDeviceFlagAHardwareEventHas() async throws {
        let flags = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.shift.rawValue | UInt(NX_DEVICERSHIFTKEYMASK))
        _ = input().deliver([.key(.down(.shift), Self.key(.flagsChanged, .shift, flags: flags))], then: nil)

        try await record.until(1)
        #expect(record.names == ["flags \(Self.shift) \(flags.rawValue)"])
    }

    // A modifier goes up with the flags of those still down, as hardware sends it.
    @Test func releasesKeysAndModifiersWithTheFlagsStillDown() async throws {
        let input = input()
        let both = NSEvent.ModifierFlags(
            rawValue: NSEvent.ModifierFlags.shift.rawValue | UInt(NX_DEVICELSHIFTKEYMASK | NX_DEVICERSHIFTKEYMASK))
        _ = input.deliver(
            [
                .key(.down(.shift), Self.key(.flagsChanged, .shift, flags: both)),
                .key(.down(.rightShift), Self.key(.flagsChanged, .rightShift, flags: both)),
                .key(.down(.a), Self.key(.keyDown, .a, flags: both)),
            ], then: nil)
        try await record.until(3)

        _ = input.deliver([.key(.up(.a), nil), .key(.up(.shift), nil), .key(.up(.rightShift), nil)], then: nil)

        try await record.until(6)
        let rightDown = NSEvent.ModifierFlags.shift.rawValue | UInt(NX_DEVICERSHIFTKEYMASK)
        #expect(
            Array(record.names.suffix(3)) == [
                "up \(Self.a)", "flags \(Self.shift) \(rightDown)", "flags \(Self.rightShift) 0",
            ])
    }

    @Test func runsAStepInItsPlaceAmongTheKeys() async throws {
        let record = record
        _ = input().deliver(
            [
                .key(.down(.a), Self.key(.keyDown, .a)), .perform { record.add("menus") },
                .key(.up(.a), Self.key(.keyUp, .a)),
            ], then: nil)

        try await record.until(3)
        #expect(record.names == ["down \(Self.a) 0", "menus", "up \(Self.a)"])
    }

    // A Linux guest gets what the router made: Control for ⌘ in Mac Style, in the ANSI code of the key's place.
    @Test func makesEventsForAGuestThatTakesTransitions() async throws {
        let commandC = Self.key(.keyDown, .c, flags: .command)
        let isoSection = Self.key(.keyDown, code: 0x0A)
        _ = input(passesEvents: false).deliver(
            [
                .key(.down(.control), nil), .key(.down(.c), commandC), .key(.up(.c), nil), .key(.up(.control), nil),
                .key(.down(.grave), isoSection),
            ], then: nil)

        try await record.until(5)
        let c = MacKeyCodes.code(of: .c)!
        #expect(
            record.names == [
                "flags \(Self.control) \(Self.controlFlags)", "down \(c) \(Self.controlFlags)", "up \(c)",
                "flags \(Self.control) 0", "down 50 0",
            ])
    }

    // On an ISO keyboard macOS swaps the codes of the key left of 1 and the key next to left Shift: a release the router
    // makes for a macOS guest names the key as the person's press did.
    @Test func aMadeReleaseNamesTheKeyAsThePersonsPressDid() async throws {
        let iso: Int64 = 41
        let press = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 0x32, keyDown: true))
        // A new event takes the modifiers the Mac's keyboard holds now.
        press.flags = []
        press.setIntegerValueField(.keyboardEventKeyboardType, value: iso)
        let event = try #require(NSEvent(cgEvent: press))
        let input = input()
        _ = input.deliver([.key(.down(.intlBackslash), event)], then: nil)
        try await record.until(1)

        _ = input.deliver([.key(.up(.intlBackslash), nil)], then: nil)

        try await record.until(2)
        #expect(record.names == ["down 50 0", "up 50"])
        #expect(record.keyboardTypes == [iso, iso])
    }

    @Test func aKeyNoKeyNamesReachesOnlyAGuestThatTakesEvents() async throws {
        let function = Self.key(.flagsChanged, code: MacKeyCodes.function, flags: .function)
        _ = input(passesEvents: false).deliver([.event(function), .key(.down(.a), nil)], then: nil)
        try await record.until(1)
        #expect(record.names == ["down \(Self.a) 0"])
    }

    // An agent's held Shift stays in every event the person's keys make, so neither lets go of the other's.
    @Test func agentHeldShiftSurvivesThePersonsControl() async throws {
        state.flags.formUnion(InputSynthesizer.flags(.shift))
        _ = input(passesEvents: false).deliver([.key(.down(.control), nil), .key(.up(.control), nil)], then: nil)

        try await record.until(2)
        #expect(
            record.names == [
                "flags \(Self.control) \(Self.controlFlags | Self.shiftFlags)",
                "flags \(Self.control) \(Self.shiftFlags)",
            ])
    }
}
