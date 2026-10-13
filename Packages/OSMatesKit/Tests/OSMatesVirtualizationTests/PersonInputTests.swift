import AppKit
import IOKit.hidsystem
import OSMatesDomain
import Testing

@testable import OSMatesVirtualization

// The person's input reaches the framework's view in order, paced as the view needs (ADR-0048).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct PersonInputTests {
    // What the view and AppKit got, in order, and when.
    final class Record {
        var entries: [(String, ContinuousClock.Instant)] = []

        var names: [String] { entries.map(\.0) }

        func add(_ name: String) {
            entries.append((name, .now))
        }

        func gap(before index: Int) -> Duration {
            entries[index].1 - entries[index - 1].1
        }
    }

    final class RecordingView: NSView {
        let record: Record

        init(_ record: Record) {
            self.record = record
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            nil
        }

        override func keyDown(with event: NSEvent) {
            record.add("down \(event.keyCode)")
        }

        override func keyUp(with event: NSEvent) {
            record.add("up \(event.keyCode)")
        }

        override func flagsChanged(with event: NSEvent) {
            record.add("flags \(event.keyCode) \(event.modifierFlags.rawValue & Self.shown)")
        }

        // The independent and device-dependent flags of Shift and Command.
        static let shown =
            NSEvent.ModifierFlags.shift.rawValue | NSEvent.ModifierFlags.command.rawValue
            | UInt(NX_DEVICELSHIFTKEYMASK | NX_DEVICERSHIFTKEYMASK | NX_DEVICELCMDKEYMASK)
    }

    let record: Record
    let input: PersonInput

    init() {
        let record = Record()
        self.record = record
        input = PersonInput(view: RecordingView(record)) { event in record.add("posted \(event.type.rawValue)") }
    }

    func until(_ count: Int) async throws {
        for _ in 0..<500 where record.entries.count < count {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(record.entries.count == count, "\(record.names)")
    }

    static func key(_ type: NSEvent.EventType, _ key: Key, flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: flags, timestamp: 1, windowNumber: 0, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: MacKeyCodes.code(of: key) ?? 0)!
    }

    static func button(_ type: NSEvent.EventType, at timestamp: TimeInterval) -> NSEvent {
        NSEvent.mouseEvent(
            with: type, location: .zero, modifierFlags: [], timestamp: timestamp, windowNumber: 0, context: nil,
            eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
    }

    static let a = MacKeyCodes.code(of: .a)!
    static let shift = MacKeyCodes.code(of: .shift)!
    static let rightShift = MacKeyCodes.code(of: .rightShift)!
    static let command = MacKeyCodes.code(of: .command)!
    static let down = NSEvent.EventType.leftMouseDown.rawValue
    static let up = NSEvent.EventType.leftMouseUp.rawValue

    @Test func goesAtOnceWhenNothingWaits() {
        let click = Self.button(.leftMouseDown, at: 1)
        #expect(input.deliver([], then: click) === click)
        #expect(input.passes(Self.button(.leftMouseUp, at: 2)) != nil)
        #expect(record.entries.isEmpty)
    }

    @Test func keysGoInOrderOnePerTurn() async throws {
        _ = input.deliver(
            [.key(Self.key(.keyDown, .a)), .key(Self.key(.keyUp, .a)), .key(Self.key(.keyDown, .b))], then: nil)

        try await until(3)
        #expect(record.names == ["down \(Self.a)", "up \(Self.a)", "down \(MacKeyCodes.code(of: .b)!)"])
        #expect(record.gap(before: 1) >= InputSynthesizer.keystrokeInterval)
        #expect(record.gap(before: 2) >= InputSynthesizer.keystrokeInterval)
    }

    // A click that follows a held-back Command waits for the handover, and its release stays behind it.
    @Test func aButtonAfterAKeyWaitsForTheHandover() async throws {
        let click = Self.button(.leftMouseDown, at: 1)
        let release = Self.button(.leftMouseUp, at: 2)

        #expect(input.deliver([.key(Self.key(.flagsChanged, .command, flags: .command))], then: click) == nil)
        #expect(input.passes(release) == nil)

        try await until(3)
        #expect(Array(record.names.dropFirst()) == ["posted \(Self.down)", "posted \(Self.up)"])
        #expect(record.gap(before: 1) >= InputSynthesizer.handoverInterval)
        #expect(input.isRedelivered(click) && input.isRedelivered(release))
        #expect(!input.isRedelivered(click), "once")
    }

    @Test func aKeyAfterAButtonWaitsForTheHandover() async throws {
        _ = input.deliver([.key(Self.key(.keyDown, .a))], then: Self.button(.leftMouseDown, at: 1))
        try await until(2)

        _ = input.deliver([.key(Self.key(.keyUp, .a))], then: nil)

        try await until(3)
        #expect(record.gap(before: 2) >= InputSynthesizer.handoverInterval)
    }

    // The view ignores a press without its key's device-dependent flag, which hardware events carry.
    @Test func givesAModifierItsDeviceFlag() async throws {
        _ = input.deliver([.key(Self.key(.flagsChanged, .shift, flags: .shift))], then: nil)

        try await until(1)
        let flags = NSEvent.ModifierFlags.shift.rawValue | UInt(NX_DEVICELSHIFTKEYMASK)
        #expect(record.names == ["flags \(Self.shift) \(flags)"])
    }

    @Test func keepsTheDeviceFlagAHardwareEventHas() async throws {
        let flags = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.shift.rawValue | UInt(NX_DEVICERSHIFTKEYMASK))
        _ = input.deliver([.key(Self.key(.flagsChanged, .shift, flags: flags))], then: nil)

        try await until(1)
        #expect(record.names == ["flags \(Self.shift) \(flags.rawValue)"])
    }

    // A modifier goes up with the flags of those still down, as hardware sends it.
    @Test func releasesKeysAndModifiersWithTheFlagsStillDown() async throws {
        _ = input.deliver([.release([Self.a, Self.shift, Self.rightShift])], then: nil)

        try await until(3)
        let rightDown = NSEvent.ModifierFlags.shift.rawValue | UInt(NX_DEVICERSHIFTKEYMASK)
        #expect(record.names == ["up \(Self.a)", "flags \(Self.shift) \(rightDown)", "flags \(Self.rightShift) 0"])
    }

    @Test func runsAStepInItsPlaceAmongTheKeys() async throws {
        let record = record
        _ = input.deliver(
            [.key(Self.key(.keyDown, .a)), .perform { record.add("menus") }, .key(Self.key(.keyUp, .a))], then: nil)

        try await until(3)
        #expect(record.names == ["down \(Self.a)", "menus", "up \(Self.a)"])
    }
}
