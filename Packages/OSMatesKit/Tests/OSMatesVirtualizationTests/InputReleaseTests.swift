import AppKit
import IOKit.hidsystem
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesVirtualization

// A takeover cancels the agent's action, which leaves what it pressed for the release that follows: keys first, then
// modifiers with their device flags, then the buttons after the handover (ADR-0085).
extension InputSynthesizerTests {
    static let shift = MacKeyCodes.code(of: .shift)!
    static let shifted = NSEvent.ModifierFlags.shift.rawValue | UInt(NX_DEVICELSHIFTKEYMASK)

    @Test func aCancelledShiftClickLeavesShiftForTheRelease() async throws {
        let clock = ManualClock()
        let (synthesizer, state) = paced(by: clock)
        let click = Task {
            try await synthesizer.perform([
                .click(at: DisplayPoint(x: 5, y: 5), button: .left, count: 1, modifiers: [.shift])
            ])
        }
        // Shift goes down at once, and the click waits for the handover.
        try await eventually { record.entries.count == 1 && clock.sleepers == 1 }

        click.cancel()
        let result = await click.result

        guard case .failure(let error) = result, error is CancellationError else {
            Issue.record("the click ended with \(result)")
            return
        }
        #expect(record.names == ["flags \(Self.shift) \(Self.shifted)"], "no release from the cancelled click")
        #expect(state.flags.contains(.shift))
        try await InputRecord.driving(clock) { await synthesizer.releaseHeld() }
        #expect(record.names.last == "flags \(Self.shift) 0")
        #expect(!state.flags.contains(.shift))
    }

    @Test func releaseHeldLetsAHeldLetterUp() async throws {
        let synthesizer = synthesizer()
        try await synthesizer.perform([.keyDown(.w)])

        await synthesizer.releaseHeld()

        let w = MacKeyCodes.code(of: .w)!
        #expect(record.names == ["down \(w) 0", "up \(w)"])
        #expect(state.keys.isEmpty)
    }

    @Test func releaseHeldLetsButtonsAndModifiersUp() async throws {
        let synthesizer = synthesizer()
        try await synthesizer.perform([
            .keyDown(.capsLock), .keyDown(.shift), .keyDown(.a), .buttonDown(.right, at: DisplayPoint(x: 9, y: 9)),
        ])
        let before = record.names.count

        await synthesizer.releaseHeld()

        let a = MacKeyCodes.code(of: .a)!
        let released = Array(record.names.dropFirst(before))
        #expect(released.first == "up \(a)")
        #expect(released.contains("flags \(Self.shift) 0"))
        #expect(released.last == "release 1", "\(released)")
        #expect(state.flags.contains(.capsLock), "Caps Lock is a toggle")
        #expect(state.buttons.isEmpty && state.keys.isEmpty && !state.flags.contains(.shift))
    }

    @Test func aCancelledDragLeavesItsButtonForTheRelease() async throws {
        let synthesizer = synthesizer()
        let drag = Task {
            try await synthesizer.perform([
                .drag(path: [DisplayPoint(x: 1, y: 1), DisplayPoint(x: 90, y: 90)], button: .left, modifiers: [])
            ])
        }
        // The view records the move and the press, not the drag's moves.
        try await record.until(2)

        drag.cancel()
        _ = await drag.result

        #expect(!record.names.contains("release 0"))
        #expect(state.buttons == [.left])
        await synthesizer.releaseHeld()
        #expect(record.names.last == "release 0")
    }

    @Test func releaseHeldWithNothingDownSendsNothing() async throws {
        await synthesizer().releaseHeld()

        #expect(record.names.isEmpty)
    }
}
