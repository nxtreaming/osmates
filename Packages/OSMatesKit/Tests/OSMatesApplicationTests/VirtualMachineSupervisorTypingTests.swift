import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// Only the worker maps text on a Windows guest's layout; osmatesd checks Linux and macOS text against US up front
// (ADR-0115).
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
        control.refuseTyping(.character("ậ", layout: "040C040C"))
        let before = control.performed.count

        // The refusal names no character of the password.
        await #expect(throws: ServiceError.notTypeable(.password(layout: "040C040C"), signingInTo: "win")) {
            try await supervisor.signIn("win", assumingLocked: false)
        }
        #expect(control.performed.count == before + 1, "Control woke the screen; the password went nowhere")
        let explanation = ServiceError.notTypeable(.password(layout: "040C040C"), signingInTo: "win").explanation
        #expect(explanation.actions == [.setPassword(machine: "win")])
        #expect(!explanation.problem.description.contains("ậ") && !explanation.problem.description.contains("U+"))

        control.refuseTyping(nil)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        Task {
            try? await Task.sleep(for: .milliseconds(50))
            control.guest.session = GuestSessionState(isGraphical: true, user: "dat", isLocked: false)
        }
        #expect(try await supervisor.signIn("win", assumingLocked: false).status == .verified)
        #expect(Array(control.performed.suffix(2)) == [.type("mật khẩu"), .press(Keystroke(.return))])
    }
}
