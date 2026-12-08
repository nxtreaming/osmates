import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// Text a client or an agent types at Windows' login or lock screen waits until a text box of the screen has the
// keyboard, its password box or another as a user name box, after the Control a sign-in presses too (ADR-0145).
extension VirtualMachineSupervisorTests {
    static let typed: [InputAction] = [.type("hello"), .press(Keystroke(.return))]

    @Test func typingAtWindowsLoginScreenWaitsForThePasswordBox() async throws {
        let supervisor = makeSupervisor(signInFocus: .seconds(3600))
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        control.guest.setLoginFocus([.nothing, .passwordBox])
        let before = control.performed.count

        try await supervisor.perform(Self.typed, on: machine.id, by: .client(UUID()), origin: .person, frame: nil)

        #expect(
            Array(control.performed.dropFirst(before))
                == [.press(Keystroke(.control)), .press(Keystroke(.control))] + Self.typed)
        #expect(control.guest.loginFocusWaits.count == 2)
    }

    @Test func typingAtWindowsLoginScreenGoesIntoAUserNameBox() async throws {
        let supervisor = makeSupervisor(signInFocus: .seconds(3600))
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        control.guest.setLoginFocus([.textBox])
        let before = control.performed.count

        try await supervisor.perform(Self.typed, on: machine.id, by: .client(UUID()), origin: .person, frame: nil)

        #expect(Array(control.performed.dropFirst(before)) == [.press(Keystroke(.control))] + Self.typed)
        #expect(control.guest.loginFocusWaits.count == 1)
    }

    // OK after a refused password takes no text, so the text waits until a box has the keyboard.
    @Test func typingWaitsPastAControlThatTakesNoText() async throws {
        let supervisor = makeSupervisor(signInFocus: .seconds(3600))
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        control.guest.setLoginFocus([.otherControl, .textBox], atOnce: true)
        let before = control.performed.count

        try await supervisor.perform(Self.typed, on: machine.id, by: .client(UUID()), origin: .person, frame: nil)

        #expect(
            Array(control.performed.dropFirst(before))
                == [.press(Keystroke(.control)), .press(Keystroke(.control))] + Self.typed)
    }

    @Test func typingAtALockedAccountWaitsForThePasswordBoxToo() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.guest.session = GuestSessionState(isGraphical: true, user: "me", isLocked: true)
        let before = control.performed.count

        let agent = InputCaller.agent(
            .process(MachineOwner(processIdentifier: 300, startedAt: Date(timeIntervalSince1970: 300))))
        try await supervisor.perform(Self.typed, on: machine.id, by: agent, origin: .agent, frame: nil)

        #expect(Array(control.performed.dropFirst(before)) == [.press(Keystroke(.control))] + Self.typed)
    }

    @Test func typingAtTheDesktopPressesNothingFirst() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.guest.session = GuestSessionState(isGraphical: true, user: "me", isLocked: false)
        let before = control.performed.count

        try await supervisor.perform(Self.typed, on: machine.id, by: .client(UUID()), origin: .person, frame: nil)

        #expect(Array(control.performed.dropFirst(before)) == Self.typed)
        #expect(control.guest.loginFocusWaits.isEmpty)
    }

    // Keys alone go as named: Control, Return or Escape at the login screen are the reader's own.
    @Test func keysWithoutTextGoAtOnce() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        let before = control.performed.count

        try await supervisor.perform(
            [.press(Keystroke(.escape))], on: machine.id, by: .client(UUID()), origin: .person, frame: nil)

        #expect(Array(control.performed.dropFirst(before)) == [.press(Keystroke(.escape))])
        #expect(control.guest.loginFocusWaits.isEmpty)
    }

    @Test(arguments: [LoginFocus.nothing, .otherControl])
    func typesNothingWhileNoTextBoxGetsTheKeyboard(_ focus: LoginFocus) async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        control.guest.setLoginFocus([focus])
        let before = control.performed.count

        await #expect(throws: ServiceError.loginScreenKeptKeys(machine: "win", focus: focus, seconds: 1)) {
            try await supervisor.perform(Self.typed, on: machine.id, by: .client(UUID()), origin: .person, frame: nil)
        }

        #expect(Set(control.performed.dropFirst(before)) == [.press(Keystroke(.control))])
    }

    // OSMates' own presses, as a sign-in's, and the person's window are not held to the box.
    @Test func osmatesOwnTypingIsNotHeld() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        control.guest.setLoginFocus([.nothing])
        let before = control.performed.count

        try await supervisor.perform(Self.typed, on: machine.id, frame: nil)

        #expect(Array(control.performed.dropFirst(before)) == Self.typed)
    }
}
