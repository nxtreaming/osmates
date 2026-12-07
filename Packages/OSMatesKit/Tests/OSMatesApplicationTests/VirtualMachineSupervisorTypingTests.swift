import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// Only the worker maps text on a Windows or macOS guest's layout, or refuses a Linux guest's; osmatesd checks Linux and
// macOS text against US up front (ADR-0115, ADR-0125, ADR-0165).
extension VirtualMachineSupervisorTests {
    @Test func refusesAClientsKeystrokes() async throws {
        let supervisor = makeSupervisor()
        let spec = try await runningMachineWithDisplay(supervisor)
        await #expect(throws: ServiceError.invalidInput(InputError.invalidKeystrokes.description)) {
            try await supervisor.perform([.keystrokes([KeystrokeRun(keys: [.a])])], on: spec.id)
        }
        #expect(control.performed.isEmpty)
    }

    @Test func checksALinuxGuestsTextAgainstUSBeforeTheWorker() async throws {
        let supervisor = makeSupervisor()
        let spec = try await runningMachineWithDisplay(supervisor)
        await #expect(throws: ServiceError.notTypeable(.character("é", layout: nil))) {
            try await supervisor.perform([.type("café")], on: spec.id)
        }
        #expect(control.performers.isEmpty, "the worker was not asked")
        try await supervisor.perform([.type("cafe")], on: spec.id)
        #expect(control.performed == [.type("cafe")])
    }

    // The password goes to the worker, which types it on the guest's layout; its refusal says how to get past it, and
    // nothing was typed, so no attempt counts as failed.
    @Test func signingInPassesTheWorkersRefusalOnWithAWayOut() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        try secrets.store("mật khẩu", for: machine.id.description)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        control.refuseTyping(.character("ậ", layout: .windows("040C040C")))
        let before = control.performed.count

        // The refusal names no character of the password.
        await #expect(throws: ServiceError.notTypeable(.password(layout: .windows("040C040C")), signingInTo: "win")) {
            try await supervisor.signIn("win", assumingLocked: false)
        }
        #expect(control.performed.count == before + 1, "Control woke the screen; the password went nowhere")
        let explanation = ServiceError.notTypeable(.password(layout: .windows("040C040C")), signingInTo: "win")
            .explanation
        #expect(explanation.actions == [.setPassword(machine: "win")])
        #expect(!explanation.problem.description.contains("ậ") && !explanation.problem.description.contains("U+"))

        control.refuseTyping(nil)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        let guest = control.guest
        control.onPerform = { actions in
            if actions.contains(.press(Keystroke(.return))) {
                guest.session = GuestSessionState(isGraphical: true, user: "me", isLocked: false)
            }
        }
        #expect(try await supervisor.signIn("win", assumingLocked: false).status == .verified)
        #expect(Array(control.performed.suffix(2)) == [.type("mật khẩu"), .press(Keystroke(.return))])
    }

    // A macOS machine set up with Dvorak, which the library holds with its password.
    func dvorakMac() async throws -> MachineConfiguration {
        let machine = MachineConfiguration(
            name: "mac", operatingSystem: .macOS, cpuCount: 2, memorySize: 4 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1920, height: 1200, scale: 2),
            source: ImageSource(
                image: RestoreImage.catalogID, build: "26A434", version: "27.0.1",
                macOSLocale: FakeHostLocale.london),
            account: GuestAccount(user: "ana"))
        try await store.update(machine)
        try secrets.store("s3cret-pass", for: machine.id.description)
        return machine
    }

    // OSMates cannot read the login window's layout; the person signs in at the window (ADR-0125).
    @Test func aSignInOnAnotherLayoutSaysToUseTheWindow() async throws {
        let supervisor = makeSupervisor()
        let machine = try await dvorakMac()
        try await run(machine, in: supervisor, worker: 12)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        let refusal = TypingRefusal.loginWindow(installed: "com.apple.keylayout.Dvorak")
        control.refuseTyping(refusal)

        await #expect(throws: ServiceError.notTypeable(refusal, signingInTo: "mac")) {
            try await supervisor.signIn("mac", assumingLocked: false)
        }
        let explanation = ServiceError.notTypeable(refusal, signingInTo: "mac").explanation
        #expect(explanation.suggestion == "Sign in at the machine's window.")
        #expect(explanation.actions.isEmpty)
    }

    // Nothing was typed, so no attempt counts against the account, and a later sign-in on U.S. goes.
    @Test func aRefusedSignInIsNotAFailedLogon() async throws {
        let supervisor = makeSupervisor()
        let machine = try await dvorakMac()
        try await run(machine, in: supervisor, worker: 13)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        control.refuseTyping(.loginWindow(installed: "com.apple.keylayout.Dvorak"))
        let before = control.performed.count

        await #expect(throws: ServiceError.self) { try await supervisor.signIn("mac", assumingLocked: false) }

        #expect(!control.performed.dropFirst(before).contains(.type("s3cret-pass")))
        control.refuseTyping(nil)
        let guest = control.guest
        control.onPerform = { actions in
            if actions.contains(.press(Keystroke(.return))) {
                guest.session = GuestSessionState(isGraphical: true, user: "ana", isLocked: false)
            }
        }
        #expect(try await supervisor.signIn("mac", assumingLocked: false).status == .verified)
    }

    // The bound counts the most a request types and the wait for the layout, as for Windows: a worker that answers
    // between the two bounds answers a macOS or Linux machine's request, whose worker asks for the layout (ADR-0165),
    // and not one of no system's. The bounds count on a clock only the test moves, to between the two.
    @Test func aTypingRequestWaitsForTheLayout() async throws {
        let actions: [InputAction] = [.type("hi")]
        let plain = InputAction.answerBound(actions)
        let mapped = InputAction.answerBound(actions, typesOnGuestLayout: true)
        #expect(mapped - plain > .milliseconds(800))
        let clock = ManualClock()
        let supervisor = answeringSupervisor(clock: clock)
        for (worker, system) in [(Int32(7), GuestOperatingSystem?.some(.macOS)), (8, .linux), (9, nil)] {
            var spec = Fixtures.spec(name: system?.rawValue.lowercased() ?? "plain")
            spec.display = DisplaySpec(width: 1024, height: 768)
            spec.guestSystem = system
            let control = FakeMachineControl()
            _ = try await supervisor.start(spec)
            _ = try await supervisor.checkIn(spec.id, worker: worker, control: control)
            try await supervisor.report(.running, detail: nil, for: spec.id)
            control.hang("perform")
            let performing = Task { [spec] in try await supervisor.perform(actions, on: spec.id) }
            try #require(
                try await Waiting.until(on: ContinuousClock(), timeout: .seconds(30), every: .milliseconds(5)) {
                    clock.sleepers == 1
                })
            clock.advance(by: (plain + mapped) / 2)
            #expect(
                clock.sleepers == (system == nil ? 0 : 1),
                "\(String(describing: system)): only a bound without the layout's wait has passed")
            // The worker answers now, between the bounds; past its bound, a request has failed without the answer.
            if system != nil {
                control.answer("perform")
            }
            var failure: (any Error)?
            do {
                try await Self.value(of: performing)
            } catch {
                failure = error
            }
            control.answer("perform")
            if system != nil {
                #expect(
                    failure == nil,
                    "the \(String(describing: system)) bound waits for the layout: \(String(describing: failure))")
            } else {
                #expect(failure != nil, "a machine of no system's bound has no layout's wait")
            }
            // The bound's wait ends with its request.
            try #require(
                try await Waiting.until(on: ContinuousClock(), timeout: .seconds(30), every: .milliseconds(5)) {
                    clock.sleepers == 0
                })
        }
    }
}
