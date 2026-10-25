import Foundation
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication

// ADR-0080: a macOS creation's set-up boot, through the keyboard, the screen and vsock of its first login.
@Suite(.timeLimit(.minutes(1))) struct MacOSSetUpTests {
    static let user = "ana"
    static let password = "s3cret-pass"

    // The set-up agent listens once its command was typed, and its installer brings the root agent up.
    final class Guest: Sendable {
        private struct State {
            var input: [InputAction] = []
            var journal: [String] = []
            var notedFlushes = 0
            var steps: [CreationStep] = []
            var reads = 0
            var readsWhileHeld = 0
            var stopRequests = 0
            var stopped = false
            var desktopAfterReads = 0
            var listens = true
            var installer = GuestCommandResult(
                exitCode: 0, standardOutput: Data("installer: The install was successful.\n".utf8))
            var installerStartsRootAgent = true
            var stops = true
            var holdsAt: InputAction?
            var heldSince: SuspendingClock.Instant?
            var heldBefore = Duration.zero
        }

        private let state = Mutex(State())
        let screen: FakeMacScreen
        let setUpAgent: FakeGuestAgent
        let rootAgent = FakeGuestAgent(identity: FakeGuestAgent.identity(system: .macOS))

        init() {
            let box = Box()
            screen = FakeMacScreen(user: MacOSSetUpTests.user) { box.guest?.input ?? [] }
            setUpAgent = FakeGuestAgent(identity: FakeGuestAgent.identity(system: .macOS)) { command in
                box.guest?.ranInstaller(command) ?? GuestCommandResult(exitCode: 1)
            }
            rootAgent.isReachable = false
            box.guest = self
        }

        // Lets the screen and the set-up agent's responder reach the guest once it exists.
        private final class Box: @unchecked Sendable {
            // Set once in the guest's init, before anything reads it.
            weak var guest: Guest?
        }

        var input: [InputAction] { state.withLock { $0.input } }
        var journal: [String] { state.withLock { $0.journal } }
        var steps: [CreationStep] { state.withLock { $0.steps } }
        var reads: Int { state.withLock { $0.reads } }
        var readsWhileHeld: Int { state.withLock { $0.readsWhileHeld } }
        var stopRequests: Int { state.withLock { $0.stopRequests } }
        var isHeld: Bool { state.withLock { $0.heldSince != nil } }

        var heldTime: Duration {
            state.withLock { state in state.heldBefore + (state.heldSince.map { .now - $0 } ?? .zero) }
        }

        // The texts typed, in order.
        var typed: [String] {
            input.compactMap { if case .type(let text) = $0 { text } else { nil } }
        }

        // The screen shows nothing but a starting desktop for this many reads.
        var desktopAfterReads: Int {
            get { state.withLock { $0.desktopAfterReads } }
            set { state.withLock { $0.desktopAfterReads = newValue } }
        }

        var listens: Bool {
            get { state.withLock { $0.listens } }
            set { state.withLock { $0.listens = newValue } }
        }

        var installer: GuestCommandResult {
            get { state.withLock { $0.installer } }
            set { state.withLock { $0.installer = newValue } }
        }

        var installerStartsRootAgent: Bool {
            get { state.withLock { $0.installerStartsRootAgent } }
            set { state.withLock { $0.installerStartsRootAgent = newValue } }
        }

        var stops: Bool {
            get { state.withLock { $0.stops } }
            set { state.withLock { $0.stops = newValue } }
        }

        // The host pauses the machine as this action comes, which the runner then refuses.
        var holdsAt: InputAction? {
            get { state.withLock { $0.holdsAt } }
            set { state.withLock { $0.holdsAt = newValue } }
        }

        func resume() {
            state.withLock { state in
                state.heldBefore += state.heldSince.map { .now - $0 } ?? .zero
                state.heldSince = nil
            }
        }

        // With the root agent's disk flushes since the last entry before it.
        func note(_ entry: String) {
            let flushes = rootAgent.diskFlushes
            state.withLock { state in
                state.journal += Array(repeating: "flush", count: flushes - state.notedFlushes)
                state.notedFlushes = flushes
                state.journal.append(entry)
            }
        }

        fileprivate func ranInstaller(_ command: GuestCommand) -> GuestCommandResult {
            note("installer \(command.arguments.joined(separator: " "))")
            let (result, starts) = state.withLock { ($0.installer, $0.installerStartsRootAgent) }
            if result.exitCode == 0, starts {
                rootAgent.isReachable = true
            }
            return result
        }

        func setUp(timing: MacOSSetUp.Timing = MacOSSetUpTests.timing) -> MacOSSetUp {
            MacOSSetUp(
                timing: timing,
                readScreen: { [self] in
                    let read = state.withLock { state in
                        state.reads += 1
                        state.readsWhileHeld += state.heldSince == nil ? 0 : 1
                        return state.reads
                    }
                    guard read > desktopAfterReads else {
                        return MacOSSetUp.Screen(lines: [], height: FakeMacScreen.height)
                    }
                    return MacOSSetUp.Screen(lines: screen.lines(), height: FakeMacScreen.height)
                },
                perform: { [self] actions in
                    try state.withLock { state in
                        if let holdsAt = state.holdsAt, actions.contains(holdsAt) {
                            state.holdsAt = nil
                            state.heldSince = .now
                        }
                        guard state.heldSince == nil else {
                            throw ServiceError.machinePaused(VirtualMachineID(), "The person paused the machine.")
                        }
                        state.input += actions
                    }
                    for action in actions {
                        switch action {
                        case .press(let keystroke): note("press \(keystroke)")
                        case .type(let text): note("type \(text)")
                        default: note("\(action)")
                        }
                    }
                },
                connectSetUpAgent: { [self] in
                    guard listens, typed.contains(MacGuestTools.setUpCommand) else {
                        throw FakeMachineError.connectionRefused
                    }
                    note("set-up agent")
                    setUpAgent.reconnect()
                    return GuestAgentConnection(identity: setUpAgent.identity, agent: setUpAgent, updater: setUpAgent)
                },
                guestAgent: { [self] wait in
                    let ends = ContinuousClock.now + wait
                    while !rootAgent.isReachable {
                        guard ContinuousClock.now < ends else {
                            throw ServiceError.guestAgentUnavailable("Nothing answered in the guest.")
                        }
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    note("root agent")
                    return rootAgent
                },
                requestStop: { [self] in
                    note("request stop")
                    state.withLock { state in
                        state.stopRequests += 1
                        state.stopped = state.stops
                    }
                },
                isStopped: { [self] in state.withLock { $0.stopped } },
                isHeld: { [self] in isHeld },
                heldTime: { [self] in heldTime },
                reportStep: { [self] step in state.withLock { $0.steps.append(step) } })
        }
    }

    static let timing = MacOSSetUp.Timing(
        budget: .seconds(20), screenPoll: .milliseconds(5), utilitiesWait: .seconds(2), appWait: .seconds(2),
        promptWait: .seconds(2), agentProbe: .milliseconds(30), setUpAgentWait: .milliseconds(300),
        setUpAgentRetry: .milliseconds(10), installerLimit: .seconds(5), agentWait: .milliseconds(300),
        stopWait: .milliseconds(300))

    func failure(
        _ guest: Guest, guestSteps: [MacOSSetUp.GuestStep] = [], timing: MacOSSetUp.Timing = MacOSSetUpTests.timing
    ) async
        -> MacOSSetUpFailure?
    {
        do {
            try await guest.setUp(timing: timing).run(user: Self.user, password: Self.password, guestSteps: guestSteps)
            return nil
        } catch let failure as MacOSSetUpFailure {
            return failure
        } catch {
            Issue.record("\(error)")
            return nil
        }
    }

    @Test func opensTerminalAndInstallsTheAgentOverTheSetUpPort() async throws {
        let guest = Guest()

        try await guest.setUp().run(user: Self.user, password: Self.password)

        #expect(
            guest.journal == [
                "press shift+command+u", "type Terminal", "press command+o", "type \(MacGuestTools.setUpCommand)",
                "set-up agent", "installer \(MacGuestTools.installArguments.joined(separator: " "))", "root agent",
                "press command+q", "press command+w", "flush", "request stop",
            ])
        let install = try #require(guest.setUpAgent.commands.first)
        #expect(install.arguments == MacGuestTools.installArguments)
        #expect(install.user == nil, "as the account the set-up agent runs as")
        #expect(install.standardInput == Data("\(Self.password)\n".utf8), "the password and a line feed, then closed")
        #expect(guest.setUpAgent.releasedProcesses.count == 1)
        #expect(!guest.setUpAgent.isConnected, "the set-up agent exits once its connection closes")
        #expect(guest.rootAgent.diskFlushes == 1)
        #expect(guest.stopRequests == 1)
        #expect(!guest.screen.lines().contains { $0.text.hasSuffix("Utilities") }, "the next login shows no window")
    }

    @Test func typesNothingUntilTheMenuBarShowsTheApp() async throws {
        let guest = Guest()
        guest.desktopAfterReads = 5

        try await guest.setUp().run(user: Self.user, password: Self.password)

        let first = try #require(guest.journal.first)
        #expect(first == "press shift+command+u")
        #expect(guest.reads > 5)
        #expect(guest.typed == ["Terminal", MacGuestTools.setUpCommand])
    }

    @Test func typesNothingUntilFinderShowsUtilities() async throws {
        let guest = Guest()
        guest.screen.opensUtilities = false

        let failure = try #require(await failure(guest))

        #expect(failure.step == .installingGuestAgent)
        #expect(failure.reason.hasPrefix("Finder did not open Utilities"), "\(failure.reason)")
        #expect(guest.typed.isEmpty)
        #expect(guest.stopRequests == 0)
    }

    @Test func typesNothingWhileAnotherAppIsInFrontOfUtilities() async throws {
        let guest = Guest()
        guest.screen.frontOverUtilities = "Installer"

        let failure = try #require(await failure(guest))

        #expect(failure.step == .installingGuestAgent)
        #expect(failure.reason.hasPrefix("Typing is for Finder, and the menu bar shows Installer"), "\(failure.reason)")
        #expect(guest.typed.isEmpty)
        #expect(guest.stopRequests == 0)
    }

    @Test func typesTheCommandOnlyAtTheAccountsPrompt() async throws {
        let guest = Guest()
        guest.screen.showsPrompt = false

        let failure = try #require(await failure(guest))

        #expect(failure.step == .installingGuestAgent)
        #expect(failure.reason.hasPrefix("Terminal did not show the prompt of ana"), "\(failure.reason)")
        #expect(failure.screen.contains { $0.hasPrefix("Terminal") })
        #expect(!guest.typed.contains(MacGuestTools.setUpCommand))
        #expect(guest.stopRequests == 0)
    }

    @Test func neverTypesThePassword() async throws {
        let guest = Guest()

        try await guest.setUp().run(user: Self.user, password: Self.password)

        #expect(guest.typed == ["Terminal", MacGuestTools.setUpCommand])
        #expect(!guest.input.contains { "\($0)".contains(Self.password) })
        #expect(!MacGuestTools.setUpCommand.contains(Self.password))
    }

    // As after a Resume that got past the installation: nothing is typed, and the machine still stops.
    @Test func skipsTheKeyboardWhenTheAgentAlreadyAnswers() async throws {
        let guest = Guest()
        guest.rootAgent.isReachable = true

        try await guest.setUp().run(user: Self.user, password: Self.password)

        #expect(guest.journal == ["root agent", "press command+w", "flush", "request stop"])
        #expect(guest.input == [.press(MacOSSetUp.closeWindow)])
        #expect(guest.setUpAgent.commands.isEmpty)
        #expect(guest.steps == [.startingMacOS, .finishing])
        #expect(guest.rootAgent.diskFlushes == 1)
    }

    @Test func failsWithTheScreenWhenTheSetUpAgentDoesNotListen() async throws {
        let guest = Guest()
        guest.listens = false

        let failure = try #require(await failure(guest))

        #expect(failure.step == .installingGuestAgent)
        #expect(failure.reason.hasPrefix("The set-up agent did not listen on vsock port 1024"), "\(failure.reason)")
        #expect(failure.screen.contains { $0.hasPrefix("OSMates is installing its guest agent") })
        #expect(failure.description.contains("; the screen showed: Terminal"), "\(failure.description)")
        #expect(guest.stopRequests == 0)
    }

    // Only the end of a long output, without the password should the guest echo it.
    @Test func keepsTheLast4KiBOfTheInstallersOutput() async throws {
        let guest = Guest()
        let head = String(repeating: "a", count: 6000)
        guest.installer = GuestCommandResult(
            exitCode: 1, standardOutput: Data("\(head)installer: Error - \(Self.password) the end".utf8))

        let failure = try #require(await failure(guest))

        #expect(failure.step == .installingGuestAgent)
        #expect(failure.reason.hasPrefix("The installer exited with 1: "), "\(failure.reason)")
        #expect(failure.reason.hasSuffix("installer: Error - ••• the end"))
        #expect(!failure.description.contains(Self.password))
        #expect(failure.reason.utf8.count < 4200)
        #expect(!guest.rootAgent.isReachable && guest.stopRequests == 0)
    }

    @Test func failsWhenTheRootAgentDoesNotAnswer() async throws {
        let guest = Guest()
        guest.installerStartsRootAgent = false

        let failure = try #require(await failure(guest))

        #expect(failure.step == .installingGuestAgent)
        #expect(failure.reason.hasPrefix("The guest agent did not answer on vsock port 1023"), "\(failure.reason)")
        #expect(guest.stopRequests == 0)
    }

    @Test func failsAtItsBudgetNamingTheStep() async throws {
        let guest = Guest()
        guest.desktopAfterReads = .max
        var timing = Self.timing
        timing.budget = .milliseconds(200)

        let failure = try #require(await failure(guest, timing: timing))

        #expect(failure.step == .startingMacOS)
        #expect(failure.reason.hasPrefix("macOS did not show Finder's desktop"), "\(failure.reason)")
        #expect(failure.reason.hasSuffix("the set-up ran out of its 200 milliseconds"), "\(failure.reason)")
        #expect(guest.input.isEmpty)
    }

    @Test func failsWhenMacOSDoesNotShutDown() async throws {
        let guest = Guest()
        guest.stops = false

        let failure = try #require(await failure(guest))

        #expect(failure.step == .finishing)
        #expect(failure.reason.hasPrefix("macOS did not shut down"), "\(failure.reason)")
    }

    // MG-11's writes come here, so that the next login uses them.
    @Test func runsLaterGuestStepsBeforeTheStop() async throws {
        let guest = Guest()
        let step = MacOSSetUp.GuestStep(name: "Setting the language") { [guest] agent in
            #expect(agent as? FakeGuestAgent === guest.rootAgent)
            guest.note("guest step")
        }
        let failing = MacOSSetUp.GuestStep(name: "Setting the layout") { _ in throw TestFailure() }

        try await guest.setUp().run(user: Self.user, password: Self.password, guestSteps: [step])
        let failure = try #require(await failure(Guest(), guestSteps: [failing]))

        #expect(
            Array(guest.journal.suffix(6)) == [
                "root agent", "guest step", "press command+q", "press command+w", "flush", "request stop",
            ])
        #expect(failure.reason == "Setting the layout failed: simulated failure")
    }

    // A pause refuses the command at Terminal's prompt; the set-up waits past its budget, then types it once.
    @Test func waitsOutAPauseWithoutCountingIt() async throws {
        let guest = Guest()
        guest.holdsAt = .type(MacGuestTools.setUpCommand)
        var timing = Self.timing
        timing.budget = .seconds(2)
        let resumed = Task {
            for _ in 0..<2000 where !guest.isHeld {
                try await Task.sleep(for: .milliseconds(5))
            }
            try await Task.sleep(for: .milliseconds(2500))
            guest.resume()
        }

        try await guest.setUp(timing: timing).run(user: Self.user, password: Self.password)
        try await resumed.value

        #expect(guest.heldTime > timing.budget)
        #expect(guest.typed == ["Terminal", MacGuestTools.setUpCommand])
        #expect(guest.readsWhileHeld == 0)
        #expect(guest.steps == [.startingMacOS, .installingGuestAgent, .finishing])
        #expect(guest.stopRequests == 1)
    }

    @Test func reportsItsSteps() async throws {
        let guest = Guest()

        try await guest.setUp().run(user: Self.user, password: Self.password)

        #expect(guest.steps == [.startingMacOS, .installingGuestAgent, .finishing])
    }
}
