import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// Text on the guest's keyboard layout and Windows shortcuts by its letters (ADR-0115).
extension VirtualMachineRunnerTests {
    func windowsMachine(keyboard: String? = nil, layout: GuestKeyboardLayout? = GuestKeyboardLayoutSamples.french)
        async throws -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>)
    {
        var spec = spec
        spec.display = DisplaySpec(width: 800, height: 600)
        spec.guestSystem = .windows
        spec.guestKeyboards = keyboard.map { [$0] }
        let (runner, machine, run, _) = try await runningMachine(spec) {
            $0.identity = FakeGuestAgent.identity(system: .windows)
            $0.setKeyboardLayout(layout)
        }
        // A client's input asks only an agent that answers already.
        _ = try await runner.guest(.info)
        return (runner, machine, run)
    }

    static let altGr: [Key] = [.control, .rightOption]

    @Test func typesTextAsOneActionOfRunsOnTheGuestsLayout() async throws {
        let (runner, machine, run) = try await windowsMachine()
        try await runner.perform([.type("azerty")], by: .agent)
        #expect(machine.performed == [.keystrokes([KeystrokeRun(keys: [.q, .w, .e, .r, .t, .y])])])
        try await runner.perform([.type("@1")], by: .agent)
        #expect(
            machine.performed.last
                == .keystrokes([
                    KeystrokeRun(modifiers: Self.altGr, keys: [.digit0]),
                    KeystrokeRun(modifiers: [.shift], keys: [.digit1]),
                ]))
        machine.finish(with: .stopped)
        await run.value
    }

    // Another caller's Shift stays held: a typed capital holds it inside the engine's run, which lifts only what it
    // pressed.
    @Test func aCapitalLeavesAnotherCallersShiftHeld() async throws {
        let (runner, machine, run) = try await windowsMachine()
        let other = InputCaller.client(UUID())
        try await runner.perform([.keyDown(.shift)], by: other)
        try await runner.perform([.type("A")], by: .agent)
        #expect(machine.performed == [.keyDown(.shift), .keystrokes([KeystrokeRun(modifiers: [.shift], keys: [.q])])])
        #expect(await runner.heldByCallers.keys(heldBy: other) == [.shift])
        await runner.callerEnded(other)
        #expect(machine.performed.last == .keyUp(.shift))
        machine.finish(with: .stopped)
        await run.value
    }

    // Windows' shortcuts follow the virtual key: Ctrl+A selects all on AZERTY. A key up lifts what its key down
    // pressed, though the layout changed meanwhile; the window's keys are the person's, as a PC's keyboard gives them.
    @Test func shortcutsFollowTheGuestsLetters() async throws {
        let (runner, machine, run) = try await windowsMachine()
        try await runner.perform([.press(Keystroke(.a, modifiers: [.control]))], by: .agent)
        #expect(machine.performed == [.press(Keystroke(.q, modifiers: [.control]))])
        try await runner.perform([.keyDown(.control), .keyDown(.a)], by: .agent)
        #expect(Array(machine.performed.suffix(2)) == [.keyDown(.control), .keyDown(.q)])
        machine.guest.setKeyboardLayout(GuestKeyboardLayoutSamples.us)
        try await runner.perform([.keyUp(.a), .keyUp(.control)], by: .agent)
        #expect(Array(machine.performed.suffix(2)) == [.keyUp(.q), .keyUp(.control)])
        try await runner.perform([.press(Keystroke(.a))], by: .agent)
        #expect(machine.performed.last == .press(Keystroke(.a)), "a key without a modifier is a position")
        machine.windowInput(.press(Keystroke(.a, modifiers: [.control])))
        try await eventually { machine.performed.last == .press(Keystroke(.a, modifiers: [.control])) }
        machine.finish(with: .stopped)
        await run.value
    }

    // A request refused before any key keeps no mapping, so a later key up lifts the key it names, not one never
    // pressed.
    @Test func aRefusedRequestKeepsNoShortcutMapping() async throws {
        let (runner, machine, run) = try await windowsMachine()
        await #expect(throws: ServiceError.self) {
            try await runner.perform([.keyDown(.control), .keyDown(.a), .type("ß")], by: .agent)
        }
        #expect(machine.performed.isEmpty)
        try await runner.perform([.keyDown(.a), .keyUp(.a)], by: .agent)
        #expect(machine.performed == [.keyDown(.a), .keyUp(.a)])
        machine.finish(with: .stopped)
        await run.value
    }

    // Without a map, only a machine installed with US, or one OSMates did not install, types US keystrokes, after a
    // check of every text before the first send.
    @Test func withoutAMapOnlyUSTypes() async throws {
        let (runner, machine, run) = try await windowsMachine(keyboard: nil, layout: nil)
        try await runner.perform([.type("hello")], by: .agent)
        #expect(machine.performed == [.type("hello")])
        await #expect(throws: ServiceError.notTypeable(.character("é", layout: nil))) {
            try await runner.perform([.type("ok"), .press(Keystroke(.return)), .type("café")], by: .agent)
        }
        #expect(machine.performed == [.type("hello")], "nothing of the request went")
        machine.finish(with: .stopped)
        await run.value

        let (french, frenchMachine, frenchRun) = try await windowsMachine(keyboard: "0000040C", layout: nil)
        await #expect(throws: ServiceError.notTypeable(.unknownLayout(installed: .windows("0000040C")))) {
            try await french.perform([.type("hello")], by: .agent)
        }
        #expect(frenchMachine.performed.isEmpty)
        frenchMachine.finish(with: .stopped)
        await frenchRun.value
    }

    @Test func anyFailureOfTheRequestIsNoMap() async throws {
        let (runner, machine, run) = try await windowsMachine(keyboard: "00000409", layout: nil)
        machine.guest.setKeyboardLayout(nil, failure: .guestRequestFailed("there is no method \"keyboard/layout\""))
        try await runner.perform([.type("hello")], by: .agent)
        #expect(machine.performed == [.type("hello")])
        machine.finish(with: .stopped)
        await run.value
    }

    // A client waits 2 s for the layout, outside the input turn; osmatesd's own sign-in waits up to 15.
    // The guest's answer waits on a clock the test moves.
    @Test(.timeLimit(.minutes(1))) func aSlowAgentGivesAClientNoMapAndSigningInAMap() async throws {
        let (runner, machine, run) = try await windowsMachine(keyboard: "00000409")
        let clock = ManualClock()
        machine.guest.clock = clock
        machine.guest.setKeyboardLayout(GuestKeyboardLayoutSamples.french, delay: .seconds(3))
        let typing = Task { try await runner.perform([.type("ab")], by: .agent) }
        try await eventually { clock.sleepers == 1 }
        try await runner.perform([.press(Keystroke(.escape))], by: .window)
        #expect(machine.performed == [.press(Keystroke(.escape))], "the wait holds no turn")
        try await typing.value
        #expect(clock.now.offset == .zero, "typed before the guest's layout could come")
        #expect(machine.performed.last == .type("ab"))
        let signingIn = Task { try await runner.perform([.type("ab")], by: .osmatesd) }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: .seconds(3))
        try await signingIn.value
        #expect(machine.performed.last == .keystrokes([KeystrokeRun(keys: [.q, .b])]))
        machine.finish(with: .stopped)
        await run.value
    }

    // The exact bound on the guest's layout, before any key; osmatesd's sign-in has none (ADR-0066 point 8).
    @Test func mappedTextOverThirtySecondsIsRefusedBeforeAnyKey() async throws {
        let (runner, machine, run) = try await windowsMachine()
        let long = String(repeating: "@a", count: 600)
        await #expect(throws: ServiceError.self) { try await runner.perform([.type(long)], by: .agent) }
        #expect(machine.performed.isEmpty)
        try await runner.perform([.type(long)], by: .osmatesd)
        #expect(machine.performed.count == 1)
        machine.finish(with: .stopped)
        await run.value
    }

    // A Linux guest that says no layout, and was set up with none, types on US as before (ADR-0165).
    @Test func aLinuxGuestWithoutAnAnswerTypesOnUS() async throws {
        var spec = spec
        spec.display = DisplaySpec(width: 800, height: 600)
        spec.guestSystem = .linux
        let (runner, machine, run, _) = try await runningMachine(spec) {
            $0.setKeyboardLayout(GuestKeyboardLayoutSamples.french)
        }
        _ = try await runner.guest(.info)
        await #expect(throws: ServiceError.notTypeable(.character("é", layout: nil))) {
            try await runner.perform([.type("é")], by: .agent)
        }
        try await runner.perform([.type("a"), .press(Keystroke(.a, modifiers: [.control]))], by: .agent)
        #expect(machine.performed == [.type("a"), .press(Keystroke(.a, modifiers: [.control]))])
        #expect(machine.guest.keyboardLayoutRequests == 0 && machine.guest.localeRequests == 2)
        machine.finish(with: .stopped)
        await run.value
    }

    // OSMates types only on us; another layout refuses before any key, so auto pastes, with Control and the key that
    // gives v (ADR-0165).
    @Test func aLinuxGuestOnAnotherLayoutRefusesTextAndMovesThePasteKey() async throws {
        var spec = spec
        spec.display = DisplaySpec(width: 800, height: 600)
        spec.guestSystem = .linux
        spec.guestKeyboards = ["us"]
        let dvorak = GuestLocaleState(timeZone: "Europe/Berlin", locale: "de_DE.UTF-8", layout: "us(dvorak)")
        let (runner, machine, run, _) = try await runningMachine(spec) { $0.answerLocale(dvorak) }
        _ = try await runner.guest(.info)

        await #expect(throws: ServiceError.notTypeable(.linuxLayout("us(dvorak)"))) {
            try await runner.perform([.type("abc")], by: .agent)
        }
        #expect(machine.performed.isEmpty)
        try await runner.perform([.paste("abc")], by: .agent)
        #expect(machine.guest.clipboardSets.map(\.content.text) == ["abc"])
        #expect(machine.performed == [.press(Keystroke(.period, modifiers: [.control]))])

        machine.guest.answerLocale(GuestLocaleState(timeZone: "Europe/Berlin", layout: "us"))
        try await runner.perform([.type("abc")], by: .agent)
        #expect(machine.performed.last == .type("abc"))
        machine.finish(with: .stopped)
        await run.value
    }

    // Without an answer, the layouts its cloud-init was given decide.
    @Test func aLinuxGuestSetUpWithAnotherLayoutRefusesWithoutAnAnswer() async throws {
        var spec = spec
        spec.display = DisplaySpec(width: 800, height: 600)
        spec.guestSystem = .linux
        spec.guestKeyboards = ["tr(f)"]
        let (runner, machine, run, _) = try await runningMachine(spec)
        _ = try await runner.guest(.info)

        await #expect(throws: ServiceError.notTypeable(.unknownLayout(installed: .linux("tr(f)")))) {
            try await runner.perform([.type("abc")], by: .agent)
        }
        try await runner.perform([.paste("abc")], by: .agent)
        #expect(machine.performed == [.press(Keystroke(.c, modifiers: [.control]))])
        machine.finish(with: .stopped)
        await run.value
    }

    // A disk image may lack cloud-init: until its agent answers, its guest is on the image's layout, and the agent's
    // install command types on US. Once the agent has answered, its cloud-init ran.
    @Test(.timeLimit(.minutes(1))) func aDiskImageWhoseAgentNeverAnsweredTypesOnUS() async throws {
        var spec = spec
        spec.display = DisplaySpec(width: 800, height: 600)
        spec.guestSystem = .linux
        spec.guestKeyboards = ["de"]
        spec.guestKeyboardsUnconfirmed = true
        let (runner, machine, run, _) = try await runningMachine(spec) { $0.isReachable = false }

        try await runner.perform([.type("mount /mnt")], by: .agent)
        #expect(machine.performed == [.type("mount /mnt")])

        machine.guest.isReachable = true
        _ = try await runner.guest(.info)
        await #expect(throws: ServiceError.notTypeable(.unknownLayout(installed: .linux("de")))) {
            try await runner.perform([.type("abc")], by: .agent)
        }
        #expect(machine.performed == [.type("mount /mnt")])
        machine.finish(with: .stopped)
        await run.value
    }
}
