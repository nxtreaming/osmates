import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// Text a client or an agent types at Windows' login or lock screen waits for its password box, as a sign-in does
// (ADR-0145).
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
    func typesNothingWhileThePasswordBoxNeverGetsTheKeyboard(_ focus: LoginFocus) async throws {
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
