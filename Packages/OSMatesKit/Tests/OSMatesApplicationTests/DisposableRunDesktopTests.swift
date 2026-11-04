import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// A Linux desktop's account has no password: a throwaway clone waits for its autologin and types nothing (ADR-0136).
extension JobQueueTests {
    @Test(.timeLimit(.minutes(1)))
    func aLinuxCloneWaitsForItsAutologin() async throws {
        let source = try await source(.linux)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        let autologin = Task {
            try? await Task.sleep(for: .milliseconds(700))
            control.guest.session = GuestSessionState(isGraphical: true, user: "dat", isLocked: false)
        }
        defer { autologin.cancel() }

        let status = try await run(
            RunRequest(source: "base", process: GuestProcessRequest(["id", "-un"], runsOnDesktop: true)),
            from: source)

        #expect(status.state == .succeeded, "\(String(describing: status.failure))")
        #expect(control.performed.isEmpty, "no sign-in is typed")
        #expect(control.guest.commands.last?.runsOnDesktop == true)
    }

    // Early in its boot a clone may answer that it is not graphical yet, then show its login screen: the program waits
    // for the account's session (group run 10's Xfce row).
    @Test(.timeLimit(.minutes(1)))
    func aLinuxCloneWaitsThroughAnswersThatAreNotGraphicalYet() async throws {
        let source = try await source(.linux)
        control.guest.session = GuestSessionState(isGraphical: false)
        let autologin = Task {
            try? await Task.sleep(for: .milliseconds(700))
            control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
            try? await Task.sleep(for: .milliseconds(700))
            control.guest.session = GuestSessionState(isGraphical: true, user: "dat", isLocked: false)
        }
        defer { autologin.cancel() }

        let status = try await run(
            RunRequest(source: "base", process: GuestProcessRequest(["id", "-un"], runsOnDesktop: true)),
            from: source)

        #expect(status.state == .succeeded, "\(String(describing: status.failure))")
        #expect(control.guest.commands.last?.runsOnDesktop == true)
    }

    // A Linux clone without a display has no desktop to wait for: the guest agent says nobody is signed in.
    @Test(.timeLimit(.minutes(1)))
    func aLinuxCloneWithoutADisplayDoesNotWait() async throws {
        var source = try await source(.linux)
        source.display = nil
        try await store.update(source)
        control.guest.session = GuestSessionState(isGraphical: false)
        let started = ContinuousClock.now

        let status = try await run(
            RunRequest(source: "base", process: GuestProcessRequest(["id", "-un"], runsOnDesktop: true)),
            from: source)

        #expect(status.state == .failed)
        #expect(
            String(describing: status.failure).contains("Nobody is signed in"), "\(String(describing: status.failure))")
        #expect(ContinuousClock.now - started < .seconds(20))
    }

    @Test(.timeLimit(.minutes(1)))
    func aLinuxLoginScreenIsRefused() async throws {
        let source = try await source(.linux)
        let jobs = JobQueue(service: supervisor, output: output, host: host, startTimeout: .milliseconds(300))
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)

        let status = try await run(
            RunRequest(source: "base", process: GuestProcessRequest(["id", "-un"], runsOnDesktop: true)),
            from: source, in: jobs)

        #expect(status.state == .failed)
        let failure = String(describing: status.failure)
        #expect(
            failure.contains(
                "base shows its login screen and its account has no password; a Linux desktop signs in by itself "
                    + "only when it starts."), "\(failure)")
        #expect(control.performed.isEmpty)
        #expect(control.guest.commands.isEmpty)
    }
}
