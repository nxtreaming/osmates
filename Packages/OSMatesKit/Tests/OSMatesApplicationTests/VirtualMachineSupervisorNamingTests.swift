import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0104: the agent's channel knows no machine; osmatesd names the one it answers for, so that the action can. The
// agent said the screen is locked, which a macOS guest cannot tell a sign-in by itself, so the action says so.
extension VirtualMachineSupervisorTests {
    @Test func aLockedScreenReachesTheCallerWithTheMachinesName() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)
        control.guest.session = GuestSessionState(isGraphical: true, user: "alice", isLocked: true)

        do {
            _ = try await supervisor.guest(.clipboardState, in: machine.id)
            Issue.record("the clipboard was read")
        } catch let error as ServiceError {
            #expect(error == .guestScreenLocked(machine: "dev", user: "alice"))
            let explanation = error.explanation
            #expect(explanation.actions == [.signIn(machine: "dev", locked: true)])
            #expect(
                explanation.problem
                    == "dev's screen is locked with \(guest: "alice") signed in, and the guest refuses the request "
                    + "until it is unlocked.")
            #expect(explanation.suggestion?.contains("alice") != true)
        }
    }

    @Test func aProgramForTheDesktopWithNobodySignedInNamesTheMachine() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)
        control.guest.session = GuestSessionState(isGraphical: true, user: nil, showsLoginScreen: true)

        await #expect(throws: ServiceError.guestNotSignedIn(machine: "dev", atScreen: nil, reason: nil)) {
            _ = try await supervisor.guest(
                .startProcess(
                    GuestProcessRequest(["notepad.exe"], runsOnDesktop: true), id: "00000000000000aa", again: false),
                in: machine.id)
        }
        let actions = ServiceError.guestNotSignedIn(machine: "dev", atScreen: nil).explanation.actions
        #expect(actions == [.signIn(machine: "dev", locked: false)])
    }

    @Test func namingFillsOnlyAMachineNobodyNamed() {
        #expect(
            ServiceError.guestPromptShows(machine: nil, user: "alice").naming("win")
                == .guestPromptShows(machine: "win", user: "alice"))
        #expect(
            ServiceError.guestScreenLocked(machine: "a", user: "alice").naming("win")
                == .guestScreenLocked(machine: "a", user: "alice"))
        let problem = HostNetworkProblem(step: .startMachine, cause: .noAnswer(afterMilliseconds: 1))
        #expect(
            ServiceError.networkUnavailable(machine: nil, problem).naming("dev")
                == .networkUnavailable(machine: "dev", problem))
        #expect(ServiceError.noSuchMachine("x").naming("dev") == .noSuchMachine("x"))
    }
}
