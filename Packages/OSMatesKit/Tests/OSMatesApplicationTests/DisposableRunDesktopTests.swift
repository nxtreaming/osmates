import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// A throwaway clone's program on its desktop (ADR-0041): the run waits for the clone to settle and signs in. The run
// counts its start and its settle on osmatesd's clock, which only the test moves, and the guest changes at the run's
// waits for its agent: the first is the start's, each after it one look of the settle. A busy runner only slows a run.
@Suite(.timeLimit(.minutes(1))) struct DisposableRunDesktopTests {
    let launcher = FakeWorkerLauncher()
    let store = FakeMachineStore()
    let host = FakeHostFileSystem()
    let control = FakeMachineControl(guest: FakeGuestAgent { _ in GuestCommandResult(exitCode: 0) })
    let clock = ManualClock()
    let supervisor: VirtualMachineSupervisor

    init() {
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: .fake(store: store),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(
                signInSettle: .milliseconds(100), signInQuiet: .milliseconds(1),
                signInVerification: .milliseconds(500), rejoinGrace: .milliseconds(10),
                signInFocus: .milliseconds(300), signInFocusRound: .milliseconds(20), clock: clock))
    }

    // Windows needs 4 GiB, which a clone checks (ADR-0079).
    func source(_ system: GuestOperatingSystem, password: String? = "secret") async throws -> MachineConfiguration {
        var source = try await supervisor.createMachine(
            MachineRequest(name: "base", image: "debian-13", cpuCount: 2, memorySize: 4 << 30, diskSize: 8 << 30))
        source.operatingSystem = system
        source.processor = ProcessorModel.standard(for: source.engine)
        source.display = DisplaySpec(width: 1024, height: 768)
        try await store.update(source)
        if system != .linux, let password {
            try await supervisor.setPassword(password, of: "base")
        }
        return source
    }

    // The job once it ended. The clone's worker checks in once launched and stops when asked; the job's wait counts
    // on the clock too, so it lasts until the job ends.
    func run(_ request: RunRequest, from source: MachineConfiguration, startTimeout: Duration = .seconds(5))
        async throws -> JobStatus
    {
        let jobs = JobQueue(
            service: supervisor, output: FakeJobOutputStore(), host: host, startTimeout: startTimeout)
        let job = try await jobs.startJob(.run(request))
        try #require(await launcher.untilLaunches(1), "the clone's worker was launched")
        let id = try #require(launcher.launched.first { $0 != source.id })
        _ = try await supervisor.checkIn(id, worker: 21, control: control)
        try await supervisor.stopsWhenAsked(id, by: control, launcher: launcher)
        try await supervisor.report(.running, detail: nil, for: id)
        let status = try await jobs.job(job.id, waiting: .seconds(30))
        #expect(status.state.isFinal, "the job ended")
        #expect(await store.configurations[id] == nil, "the clone was deleted before the job ended")
        return status
    }

    func desktopRun(_ arguments: [String]) -> RunRequest {
        RunRequest(source: "base", process: GuestProcessRequest(arguments, runsOnDesktop: true))
    }

    // As a login screen does: the password's `attempt`th typing signs the account in.
    func signsIn(with password: String = "secret", at attempt: Int = 1) {
        let typed = Locked(0)
        control.onPerform = { [control] actions in
            guard actions.contains(.type(password)) else { return }
            let count = typed.withLock { count in
                count += 1
                return count
            }
            if count == attempt {
                control.guest.session = GuestSessionState(isGraphical: true, user: "me", isLocked: false)
            }
        }
    }

    // `step` runs at each wait for the agent, with how many came before and this one.
    @discardableResult
    func atAgentWaits(_ step: @escaping @Sendable (Int) -> Void) -> Locked<Int> {
        let waits = Locked(0)
        control.onAgentWait = {
            step(
                waits.withLock { count in
                    count += 1
                    return count
                })
        }
        return waits
    }

    func typed(_ text: String) -> Int {
        control.performed.filter { $0 == .type(text) }.count
    }

    @Test
    func runsOnTheDesktopOfAThrowawayClone() async throws {
        let source = try await source(.macOS)
        host[file: "/Users/me/input.txt"] = Data("in".utf8)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        signsIn()
        var request = desktopRun(["open", "-a", "TextEdit"])
        request.copiesIn = [FileCopy(host: "/Users/me/input.txt", guest: "/tmp/input.txt")]

        let status = try await run(request, from: source)

        #expect(status.state == .succeeded, "\(String(describing: status.failure))")
        #expect(control.performed.contains(.type("secret")))
        #expect(control.guest.commands.last?.runsOnDesktop == true)
        #expect(control.guest.owner(of: "/tmp/input.txt") == "me")
    }

    // A clone that sets up its new devices shows no login screen at first.
    @Test
    func waitsForTheLoginScreenOfAThrowawayClone() async throws {
        let source = try await source(.windows)
        control.guest.session = GuestSessionState(isGraphical: true)
        signsIn()
        let typedEarly = Locked(false)
        atAgentWaits { [clock, control] wait in
            guard wait == 2 else { return }
            typedEarly.withLock { $0 = control.performed.contains(.type("secret")) }
            clock.advance(by: .milliseconds(700))
            control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        }

        let status = try await run(desktopRun(["winver.exe"]), from: source)

        #expect(status.state == .succeeded, "\(String(describing: status.failure))")
        #expect(!typedEarly.value, "typed before the login screen showed")
        #expect(control.performed.contains(.type("secret")))
        #expect(control.guest.commands.last?.runsOnDesktop == true)
    }

    // The retried sign-in types again, replacing what the box held (ADR-0145). The first one's verification ends on
    // the Mac's clock.
    @Test
    func signsInAgainAfterASignInThatSawNobody() async throws {
        let source = try await source(.windows)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        signsIn(at: 2)

        let status = try await run(desktopRun(["winver.exe"]), from: source)

        #expect(status.state == .succeeded, "\(String(describing: status.failure))")
        #expect(typed("secret") == 2)
        #expect(control.guest.commands.last?.runsOnDesktop == true)
    }

    // After a refused password LogonUI's OK keeps the keyboard, so the password is typed once, not at every attempt.
    @Test
    func failsADesktopRunThatCannotSignIn() async throws {
        let source = try await source(.windows)
        control.guest.setLoginFocus([.passwordBox, .otherControl])
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)

        let status = try await run(desktopRun(["winver.exe"]), from: source)

        #expect(status.state == .failed)
        let failure = String(describing: status.failure)
        #expect(failure.contains("could not be signed in") && failure.contains("another control"), "\(failure)")
        #expect(typed("secret") == 1)
        #expect(control.guest.commands.isEmpty)
    }

    @Test
    func failsADesktopRunWhosePasswordBoxNeverHasTheKeyboard() async throws {
        let source = try await source(.windows)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        control.guest.setLoginFocus([.nothing])

        let status = try await run(desktopRun(["winver.exe"]), from: source)

        #expect(status.state == .failed)
        let failure = String(describing: status.failure)
        #expect(failure.contains("could not be signed in") && failure.contains("Nothing was typed"), "\(failure)")
        #expect(typed("secret") == 0)
        #expect(control.guest.commands.isEmpty)
    }

    // A source without a stored password fails the run naming the source, not the clone it points at.
    @Test
    func failsADesktopRunWithoutAPassword() async throws {
        let source = try await source(.windows, password: nil)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)

        let status = try await run(desktopRun(["winver.exe"]), from: source)

        #expect(status.state == .failed)
        let failure = String(describing: status.failure)
        #expect(failure.contains("base cannot run a program on the desktop"), "\(failure)")
        #expect(failure.contains("OSMates has no password for base"), "\(failure)")
        #expect(status.failure?.explanation.actions == [.setPassword(machine: "base")], "\(failure)")
        #expect(!failure.contains("-run-"), "\(failure)")
        #expect(control.guest.commands.isEmpty)
    }

    // A Windows clone that sets itself up shows no login screen for minutes while it writes to its disks; only the
    // time it writes nothing counts toward its start timeout. Two looks see 800 ms pass while it writes.
    @Test func settlesWhileTheGuestWrites() async throws {
        let source = try await source(.windows)
        control.guest.session = GuestSessionState(isGraphical: true)
        control.sinceWrite = .milliseconds(100)
        signsIn()
        atAgentWaits { [clock, control] wait in
            switch wait {
            case 2, 3:
                clock.advance(by: .milliseconds(400))
            case 4:
                control.sinceWrite = nil
                control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
            default:
                break
            }
        }

        let status = try await run(desktopRun(["winver.exe"]), from: source, startTimeout: .milliseconds(300))

        #expect(status.state == .succeeded, "\(String(describing: status.failure))")
    }

    // The worker refuses the wait for the agent while the host holds the clone (ADR-0073 point 2), and the settle
    // ends with the clock still where it was.
    @Test func aHoldOfTheHostsEndsTheSettleAtOnce() async throws {
        let source = try await source(.windows)
        control.guest.session = GuestSessionState(isGraphical: true)
        let reason = PauseReason.volumeLow(path: "/Volumes/Low/disk.img", resumesAt: 6 << 30).description
        atAgentWaits { [control] wait in
            if wait == 2 {
                control.agentWaitRefusal = .machinePaused(VirtualMachineID(), reason)
            }
        }

        let status = try await run(desktopRun(["winver.exe"]), from: source, startTimeout: .seconds(2))

        #expect(status.state == .failed)
        let failure = String(describing: status.failure)
        #expect(failure.contains(reason) && !failure.contains("did not settle"), "\(failure)")
        #expect(control.guest.commands.isEmpty)
    }

    // MARK: - A Linux desktop (ADR-0136)

    // A Linux desktop's account has no password: a throwaway clone waits for its autologin and types nothing.
    @Test
    func aLinuxCloneWaitsForItsAutologin() async throws {
        let source = try await source(.linux)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        atAgentWaits { [clock, control] wait in
            guard wait == 2 else { return }
            clock.advance(by: .milliseconds(700))
            control.guest.session = GuestSessionState(isGraphical: true, user: "me", isLocked: false)
        }

        let status = try await run(desktopRun(["id", "-un"]), from: source)

        #expect(status.state == .succeeded, "\(String(describing: status.failure))")
        #expect(control.performed.isEmpty, "no sign-in is typed")
        #expect(control.guest.commands.last?.runsOnDesktop == true)
    }

    // Early in its boot a clone may answer that it is not graphical yet, then show its login screen: the program waits
    // for the account's session.
    @Test
    func aLinuxCloneWaitsThroughAnswersThatAreNotGraphicalYet() async throws {
        let source = try await source(.linux)
        control.guest.session = GuestSessionState(isGraphical: false)
        atAgentWaits { [clock, control] wait in
            switch wait {
            case 2:
                clock.advance(by: .milliseconds(700))
                control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
            case 3:
                clock.advance(by: .milliseconds(700))
                control.guest.session = GuestSessionState(isGraphical: true, user: "me", isLocked: false)
            default:
                break
            }
        }

        let status = try await run(desktopRun(["id", "-un"]), from: source)

        #expect(status.state == .succeeded, "\(String(describing: status.failure))")
        #expect(control.guest.commands.last?.runsOnDesktop == true)
    }

    // A Linux clone without a display has no desktop to wait for: the guest agent says nobody is signed in. A settle
    // that waited would not end, as the clock stands still.
    @Test
    func aLinuxCloneWithoutADisplayDoesNotWait() async throws {
        var source = try await source(.linux)
        source.display = nil
        try await store.update(source)
        control.guest.session = GuestSessionState(isGraphical: false)

        let status = try await run(desktopRun(["id", "-un"]), from: source)

        #expect(status.state == .failed)
        #expect(
            String(describing: status.failure).contains("Nobody is signed in"), "\(String(describing: status.failure))")
    }

    // A login screen that stays is refused at the start timeout, not a moment before.
    @Test
    func aLinuxLoginScreenIsRefused() async throws {
        let source = try await source(.linux)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        let waits = atAgentWaits { [clock] wait in
            switch wait {
            case 2: clock.advance(by: .milliseconds(299))
            case 3: clock.advance(by: .milliseconds(1))
            default: break
            }
        }

        let status = try await run(desktopRun(["id", "-un"]), from: source, startTimeout: .milliseconds(300))

        #expect(status.state == .failed)
        let failure = String(describing: status.failure)
        #expect(
            failure.contains(
                "base shows its login screen, which OSMates keeps no password for; a Linux desktop signs in by "
                    + "itself only when it starts."), "\(failure)")
        #expect(waits.value == 3, "the settle looked again after 299 ms")
        #expect(control.performed.isEmpty)
        #expect(control.guest.commands.isEmpty)
    }
}
