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

    // The worker refuses a frame its display has left without the machine's name; an agent's session gets it, and
    // the screenshot to take (ADR-0108).
    @Test(.timeLimit(.minutes(1))) func namesTheMachineOfAnOutdatedFrame() async throws {
        let supervisor = makeSupervisor()
        var spec = Fixtures.spec(name: "dev")
        spec.display = DisplaySpec(width: 1024, height: 768)
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)
        let frame = try await control.displayState().frame
        control.showSize(width: 1280, height: 800)
        let click = InputAction.click(at: DisplayPoint(x: 10, y: 10), button: .left, count: 1, modifiers: [])

        await #expect(
            throws: ServiceError.frameOutdated(
                machine: "dev", frame: frame, width: 1280, height: 800, isResizing: false)
        ) {
            try await supervisor.perform([click], on: spec.id, by: .client(UUID()), origin: .agent, frame: frame)
        }
        let refusal = ServiceError.frameOutdated(
            machine: "dev", frame: frame, width: 1280, height: 800, isResizing: false)
        #expect(refusal.explanation.actions == [.captureScreen(machine: "dev")])
        #expect(refusal.explanation.kind == .wrongInput && refusal.explanation.code == "frameOutdated")
        #expect(control.performed.isEmpty)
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
