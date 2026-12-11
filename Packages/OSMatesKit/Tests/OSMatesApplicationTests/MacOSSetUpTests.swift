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
            var asked = false
            var shownOnceAsked: String?
            var unreadableOnceAsked = false
            var unreadableWhileFinishing = 0
            var logs: [String] = []
            var desktopAfterReads = 0
            var listens = true
            var installer = GuestCommandResult(
                exitCode: 0, standardOutput: Data("installer: The install was successful.\n".utf8))
            var installerStartsRootAgent = true
            var stops = true
            var pressThrows = false
            var refusesInputAt: InputAction?
            var pkillExitCode: Int32 = 0
            var holdsAt: InputAction?
            var holdsOnceUtilitiesCloses = false
            var heldSince: Duration?
            var heldBefore = Duration.zero
            var restartsRootAgentAt: InputAction?
            var restartedAgentAnswers = true
            var restartedRootAgent: FakeGuestAgent?
            var lastInput: Duration?
            var askedAt: Duration?
            var shownAtStop: [String] = []
            var hasEnded = false
        }

        private let state = Mutex(State())
        // Time on the clock the set-up's timing counts on, from the guest's start.
        let now: @Sendable () -> Duration
        let screen: FakeMacScreen
        let setUpAgent: FakeGuestAgent
        let rootAgent: FakeGuestAgent

        init(clock: ManualClock? = nil) {
            if let clock {
                now = { clock.now.offset }
            } else {
                let start = SuspendingClock.now
                now = { start.duration(to: .now) }
            }
            let box = Box()
            screen = FakeMacScreen(user: MacOSSetUpTests.user) { box.guest?.input ?? [] }
            setUpAgent = FakeGuestAgent(identity: FakeGuestAgent.identity(system: .macOS)) { command in
                box.guest?.ranInstaller(command) ?? GuestCommandResult(exitCode: 1)
            }
            rootAgent = FakeGuestAgent(identity: FakeGuestAgent.identity(system: .macOS)) { command in
                box.guest?.ranAsRoot(command) ?? GuestCommandResult(exitCode: 1)
            }
            rootAgent.isReachable = false
            rootAgent.whenPoweredOff = { _ in box.guest?.stop("power off") }
            box.guest = self
        }

        // The root agent the runner holds: a restarted one once launchd restarted the first.
        var currentRootAgent: FakeGuestAgent {
            state.withLock { $0.restartedRootAgent } ?? rootAgent
        }

        // launchd restarts the root agent as this action comes: the first one's connection closes.
        var restartsRootAgentAt: InputAction? {
            get { state.withLock { $0.restartsRootAgentAt } }
            set { state.withLock { $0.restartsRootAgentAt = newValue } }
        }

        // False leaves the guest without an agent that answers after the restart.
        var restartedAgentAnswers: Bool {
            get { state.withLock { $0.restartedAgentAnswers } }
            set { state.withLock { $0.restartedAgentAnswers = newValue } }
        }

        var restartedRootAgent: FakeGuestAgent? {
            state.withLock { $0.restartedRootAgent }
        }

        private func restartRootAgent() {
            rootAgent.disconnect()
            let restarted = FakeGuestAgent(identity: FakeGuestAgent.identity(system: .macOS)) { [weak self] command in
                self?.ranAsRoot(command) ?? GuestCommandResult(exitCode: 1)
            }
            restarted.isReachable = restartedAgentAnswers
            restarted.whenPoweredOff = { [weak self] _ in self?.stop("power off") }
            state.withLock { $0.restartedRootAgent = restarted }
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
        var logs: [String] { state.withLock { $0.logs } }
        var isHeld: Bool { state.withLock { $0.heldSince != nil } }
        var hasEnded: Bool { state.withLock { $0.hasEnded } }
        // The screen's lines as macOS was asked to shut down.
        var shownAtStop: [String] { state.withLock { $0.shownAtStop } }

        var askedAt: Duration? { state.withLock { $0.askedAt } }

        // From the last key to the request to shut down.
        var lastInputToStop: Duration? {
            state.withLock { state in state.lastInput.flatMap { last in state.askedAt.map { $0 - last } } }
        }

        var heldTime: Duration {
            let now = now()
            return state.withLock { state in state.heldBefore + (state.heldSince.map { now - $0 } ?? .zero) }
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

        // Vision reads nothing for this many reads once the set-up is finishing.
        var unreadableWhileFinishing: Int {
            get { state.withLock { $0.unreadableWhileFinishing } }
            set { state.withLock { $0.unreadableWhileFinishing = newValue } }
        }

        // The keyboard refuses this action, as one whose input is gone.
        var refusesInputAt: InputAction? {
            get { state.withLock { $0.refusesInputAt } }
            set { state.withLock { $0.refusesInputAt = newValue } }
        }

        // What pkill exits with; any but 0 ends nothing.
        var pkillExitCode: Int32 {
            get { state.withLock { $0.pkillExitCode } }
            set { state.withLock { $0.pkillExitCode = newValue } }
        }

        // The host holds the machine at the first read that shows Utilities closed after a cmd+w.
        var holdsOnceUtilitiesCloses: Bool {
            get { state.withLock { $0.holdsOnceUtilitiesCloses } }
            set { state.withLock { $0.holdsOnceUtilitiesCloses = newValue } }
        }

        // The press stops a guest that `stops`, then throws, as a press that meets the machine stopping does.
        var pressThrows: Bool {
            get { state.withLock { $0.pressThrows } }
            set { state.withLock { $0.pressThrows = newValue } }
        }

        // A line the screen shows once macOS was asked to shut down.
        var shownOnceAsked: String? {
            get { state.withLock { $0.shownOnceAsked } }
            set { state.withLock { $0.shownOnceAsked = newValue } }
        }

        // Vision reads nothing once macOS was asked to shut down.
        var unreadableOnceAsked: Bool {
            get { state.withLock { $0.unreadableOnceAsked } }
            set { state.withLock { $0.unreadableOnceAsked = newValue } }
        }

        // The agent's power/off or the power button.
        fileprivate func stop(_ entry: String) {
            note(entry)
            let (shown, now) = (screen.lines().map(\.text), now())
            state.withLock { state in
                state.asked = true
                state.stopped = state.stops
                state.askedAt = state.askedAt ?? now
                state.shownAtStop = shown
            }
        }

        // The host pauses the machine as this action comes, which the runner then refuses.
        var holdsAt: InputAction? {
            get { state.withLock { $0.holdsAt } }
            set { state.withLock { $0.holdsAt = newValue } }
        }

        func resume() {
            let now = now()
            state.withLock { state in
                state.heldBefore += state.heldSince.map { now - $0 } ?? .zero
                state.heldSince = nil
            }
        }

        // With the root agents' disk flushes since the last entry before it.
        func note(_ entry: String) {
            let flushes = rootAgent.diskFlushes + (restartedRootAgent?.diskFlushes ?? 0)
            state.withLock { state in
                state.journal += Array(repeating: "flush", count: flushes - state.notedFlushes)
                state.notedFlushes = flushes
                state.journal.append(entry)
            }
        }

        // pkill as the account ends Terminal.
        fileprivate func ranAsRoot(_ command: GuestCommand) -> GuestCommandResult {
            note("as \(command.user ?? "root"): \(command.arguments.joined(separator: " "))")
            let exitCode = pkillExitCode
            if command.arguments == ["/usr/bin/pkill", "-TERM", "-x", "Terminal"], exitCode == 0 {
                screen.endTerminal()
            }
            return GuestCommandResult(exitCode: exitCode)
        }

        fileprivate func ranInstaller(_ command: GuestCommand) -> GuestCommandResult {
            note("installer \(command.arguments.joined(separator: " "))")
            let (result, starts) = state.withLock { ($0.installer, $0.installerStartsRootAgent) }
            if result.exitCode == 0, starts {
                rootAgent.isReachable = true
            }
            return result
        }

        // The set-up's run as the user, which says when it ended.
        func running(_ timing: MacOSSetUp.Timing) -> Task<Void, any Error> {
            Task {
                defer { state.withLock { $0.hasEnded = true } }
                try await setUp(timing: timing).run(user: MacOSSetUpTests.user, password: MacOSSetUpTests.password)
            }
        }

        func setUp(
            timing: MacOSSetUp.Timing = MacOSSetUpTests.timing,
            guestShortcuts: @escaping @Sendable ([Keystroke], any GuestAgent) async -> [Keystroke]? = { keys, _ in keys
            }
        ) -> MacOSSetUp {
            MacOSSetUp(
                timing: timing,
                readScreen: { [self] in
                    let (read, shown, unreadable) = state.withLock { state in
                        state.reads += 1
                        state.readsWhileHeld += state.heldSince == nil ? 0 : 1
                        let whileFinishing =
                            !state.asked && state.steps.last == .finishing
                            && state.unreadableWhileFinishing > 0
                        state.unreadableWhileFinishing -= whileFinishing ? 1 : 0
                        return (
                            state.reads, state.asked ? state.shownOnceAsked : nil,
                            state.asked && state.unreadableOnceAsked || whileFinishing
                        )
                    }
                    guard !unreadable else { return nil }
                    guard read > desktopAfterReads else {
                        return MacOSSetUp.Screen(lines: [], height: FakeMacScreen.height)
                    }
                    var lines = screen.lines()
                    if let shown {
                        lines.append(ScreenText(text: shown, confidence: 1, x: 900, y: 800, width: 900, height: 36))
                    }
                    let closed =
                        input.contains(.press(MacOSSetUp.closeWindow))
                        && !lines.contains { $0.text.hasSuffix("Utilities") }
                    let now = now()
                    state.withLock { state in
                        if state.holdsOnceUtilitiesCloses, closed {
                            state.holdsOnceUtilitiesCloses = false
                            state.heldSince = now
                        }
                    }
                    return MacOSSetUp.Screen(lines: lines, height: FakeMacScreen.height)
                },
                perform: { [self] actions in
                    let now = now()
                    let restarts = try state.withLock { state in
                        if let refusesAt = state.refusesInputAt, actions.contains(refusesAt) {
                            throw ServiceError.controlFailed("The keyboard is gone.")
                        }
                        if let holdsAt = state.holdsAt, actions.contains(holdsAt) {
                            state.holdsAt = nil
                            state.heldSince = now
                        }
                        guard state.heldSince == nil else {
                            throw ServiceError.machinePaused(VirtualMachineID(), "The person paused the machine.")
                        }
                        state.input += actions
                        state.lastInput = now
                        guard let restartsAt = state.restartsRootAgentAt, actions.contains(restartsAt) else {
                            return false
                        }
                        state.restartsRootAgentAt = nil
                        return true
                    }
                    if restarts {
                        restartRootAgent()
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
                    while !currentRootAgent.isReachable {
                        guard ContinuousClock.now < ends else {
                            throw ServiceError.guestAgentUnavailable("Nothing answered in the guest.")
                        }
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    note("root agent")
                    return currentRootAgent
                },
                requestStop: { [self] in
                    let throwsAfter = state.withLock { state in
                        state.stopRequests += 1
                        return state.pressThrows
                    }
                    stop("request stop")
                    if throwsAfter {
                        throw FakeMachineError.cannotRequestStop
                    }
                },
                isStopped: { [self] in state.withLock { $0.stopped } },
                isHeld: { [self] in isHeld },
                heldTime: { [self] in heldTime },
                reportStep: { [self] step in state.withLock { $0.steps.append(step) } },
                guestShortcuts: guestShortcuts,
                log: { [self] line in state.withLock { $0.logs.append(line) } })
        }
    }

    static let timing = MacOSSetUp.Timing(
        budget: .seconds(20), screenPoll: .milliseconds(5), utilitiesWait: .seconds(2), appWait: .seconds(2),
        promptWait: .seconds(2), agentProbe: .milliseconds(30), setUpAgentWait: .milliseconds(300),
        setUpAgentRetry: .milliseconds(10), installerLimit: .seconds(5), agentWait: .milliseconds(300),
        settle: .milliseconds(20), stopWait: .milliseconds(300))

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
                "press command+q", "press command+w", "root agent", "flush", "power off",
            ])
        let install = try #require(guest.setUpAgent.commands.first)
        #expect(install.arguments == MacGuestTools.installArguments)
        #expect(install.user == nil, "as the account the set-up agent runs as")
        #expect(install.standardInput == Data("\(Self.password)\n".utf8), "the password and a line feed, then closed")
        #expect(guest.setUpAgent.releasedProcesses.count == 1)
        #expect(!guest.setUpAgent.isConnected, "the set-up agent exits once its connection closes")
        #expect(guest.rootAgent.diskFlushes == 1)
        #expect(guest.rootAgent.powerOffs == 1 && guest.stopRequests == 0, "through the agent, as vm stop")
        #expect(!guest.screen.lines().contains { $0.text.hasSuffix("Utilities") }, "the next login shows no window")
    }

    // Finder missed the first cmd+w: the set-up presses again, and asks macOS to shut down only once no line reads
    // Utilities and Finder had its time to save its windows (ADR-0080 point 10).
    @Test func powersOffOnlyOnceUtilitiesIsGone() async throws {
        let guest = Guest()
        guest.screen.missedCloses = 1
        var timing = Self.timing
        timing.settle = .milliseconds(300)

        try await guest.setUp(timing: timing).run(user: Self.user, password: Self.password)

        #expect(
            guest.journal.suffix(6) == [
                "press command+q", "press command+w", "press command+w", "root agent", "flush", "power off",
            ], "\(guest.journal)")
        #expect(!guest.shownAtStop.contains { $0.hasSuffix("Utilities") }, "\(guest.shownAtStop)")
        let settled = try #require(guest.lastInputToStop)
        #expect(settled >= timing.settle, "power/off \(settled) after the last cmd+w")
    }

    // A hold while Finder saves leaves the time out: power/off comes the whole settle after the resume. The set-up's
    // clock moves only as the test moves it.
    @Test func aHoldDuringTheSettleDoesNotCount() async throws {
        let clock = ManualClock()
        let guest = Guest(clock: clock)
        guest.holdsOnceUtilitiesCloses = true
        var timing = Self.timing
        timing.settle = .milliseconds(300)
        timing.clock = clock
        let setUp = guest.running(timing)
        try await drive(clock, by: timing.screenPoll) { guest.isHeld }
        clock.advance(by: .seconds(1))
        let resumedAt = guest.now()
        guest.resume()
        try await drive(clock, by: timing.screenPoll) { guest.hasEnded }
        try await setUp.value

        let asked = try #require(guest.askedAt)
        #expect(asked - resumedAt >= timing.settle, "power/off \(asked - resumedAt) after the resume")
        #expect(guest.heldTime >= .seconds(1))
        #expect(guest.readsWhileHeld == 0)
        #expect(guest.rootAgent.powerOffs == 1 && guest.stopRequests == 0)
    }

    // Each poll of the screen is a round of the test's real time, so 3 seconds of 5 ms polls took over 30 seconds on a
    // loaded runner.
    @Test func theSettleEndsWithTheBudget() async throws {
        let clock = ManualClock()
        let guest = Guest(clock: clock)
        var timing = Self.timing
        timing.budget = .seconds(3)
        timing.settle = .seconds(30)
        timing.screenPoll = .milliseconds(100)
        timing.clock = clock
        let started = clock.now
        let setUp = guest.running(timing)

        try await drive(clock, by: timing.screenPoll) { guest.hasEnded }
        try await setUp.value

        #expect(started.duration(to: clock.now) < .seconds(10))
        #expect(guest.rootAgent.powerOffs == 1 && guest.stopRequests == 0)
    }

    // A window still there after the second cmd+w is logged with the screen, and the set-up shuts macOS down.
    @Test func logsAUtilitiesWindowThatStaysAndGoesOn() async throws {
        let guest = Guest()
        guest.screen.missedCloses = 5

        try await guest.setUp().run(user: Self.user, password: Self.password)

        #expect(guest.input.filter { $0 == .press(MacOSSetUp.closeWindow) }.count == 2)
        #expect(
            guest.logs.contains {
                $0.hasPrefix("Finder's Utilities window stays open; the screen shows: ") && $0.contains("Utilities")
            }, "\(guest.logs)")
        #expect(guest.rootAgent.powerOffs == 1 && guest.stopRequests == 0)
    }

    // cmd+q did not take, as when Terminal asks first: the root agent ends it as the account, before Finder's window
    // closes and the shutdown.
    @Test func endsTerminalThroughTheAgentWhenItDoesNotQuit() async throws {
        let guest = Guest()
        guest.screen.quitsTerminal = false

        try await guest.setUp().run(user: Self.user, password: Self.password)

        #expect(
            guest.journal.suffix(7) == [
                "press command+q", "root agent", "as ana: /usr/bin/pkill -TERM -x Terminal", "press command+w",
                "root agent", "flush", "power off",
            ], "\(guest.journal)")
        #expect(guest.rootAgent.commands.map(\.user) == [Self.user])
        #expect(guest.logs.contains("Terminal did not quit; the set-up ends it as ana."), "\(guest.logs)")
        #expect(!guest.shownAtStop.contains { $0.contains("\(Self.user)@") || $0.hasSuffix("Utilities") })
        #expect(guest.rootAgent.powerOffs == 1 && guest.stopRequests == 0)
    }

    // A screen that cannot be read does not show Terminal leave: the agent ends it, with no cmd+q.
    @Test func endsTerminalThroughTheAgentWhenTheScreenCannotBeRead() async throws {
        let guest = Guest()
        guest.unreadableWhileFinishing = 1

        try await guest.setUp().run(user: Self.user, password: Self.password)

        #expect(
            guest.journal.suffix(6) == [
                "root agent", "as ana: /usr/bin/pkill -TERM -x Terminal", "press command+w", "root agent", "flush",
                "power off",
            ], "\(guest.journal)")
        #expect(!guest.input.contains(.press(MacOSSetUp.quit)))
        #expect(
            guest.logs.contains("The menu bar does not show Terminal; the set-up ends any Terminal as ana."),
            "\(guest.logs)")
        #expect(!guest.shownAtStop.contains { $0.contains("\(Self.user)@") }, "\(guest.shownAtStop)")
        #expect(guest.rootAgent.powerOffs == 1 && guest.stopRequests == 0)
    }

    @Test func endsTerminalThroughTheAgentWhenTheKeyboardRefusesCmdQ() async throws {
        let guest = Guest()
        guest.refusesInputAt = .press(MacOSSetUp.quit)

        try await guest.setUp().run(user: Self.user, password: Self.password)

        #expect(guest.rootAgent.commands.map(\.arguments) == [["/usr/bin/pkill", "-TERM", "-x", "Terminal"]])
        #expect(
            guest.logs.contains {
                $0.hasPrefix("Terminal was not asked to quit: The keyboard did not take the input: ")
                    && $0.hasSuffix("; the set-up ends it as ana.")
            }, "\(guest.logs)")
        #expect(!guest.shownAtStop.contains { $0.contains("\(Self.user)@") }, "\(guest.shownAtStop)")
        #expect(guest.rootAgent.powerOffs == 1 && guest.stopRequests == 0)
    }

    // A Terminal that pkill does not end is logged with the screen, and the set-up still shuts macOS down.
    @Test(arguments: [false, true]) func logsATerminalItCannotEndAndGoesOn(agentAnswers: Bool) async throws {
        let guest = Guest()
        guest.screen.quitsTerminal = false
        if agentAnswers {
            guest.pkillExitCode = 2
        } else {
            guest.screen.sigtermEndsTerminal = false
            guest.rootAgent.loseAnswers(of: "process/start")
        }

        try await guest.setUp().run(user: Self.user, password: Self.password)

        let ended =
            agentAnswers
            ? "pkill could not end Terminal: it exited with 2" : "The guest agent could not end Terminal: "
        #expect(
            guest.logs.contains { $0.hasPrefix(ended) && (agentAnswers || $0.contains("process/start")) },
            "\(guest.logs)")
        #expect(
            guest.logs.contains {
                $0.hasPrefix("Terminal is still in front after it was ended; the screen shows: ")
                    && $0.contains("Terminal")
            }, "\(guest.logs)")
        #expect(guest.rootAgent.powerOffs == 1 && guest.stopRequests == 0)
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

    // Finder never shows Utilities, or another app is in front of it.
    @Test(arguments: [
        (nil, "Finder did not open Utilities"), ("Installer", "Typing is for Finder, and the menu bar shows Installer"),
    ])
    func typesNothingUntilFinderShowsUtilities(inFront app: String?, reason: String) async throws {
        let guest = Guest()
        if let app {
            guest.screen.frontOverUtilities = app
        } else {
            guest.screen.opensUtilities = false
        }

        let failure = try #require(await failure(guest))

        #expect(failure.step == .installingGuestAgent)
        #expect(failure.reason.hasPrefix(reason), "\(failure.reason)")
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

        #expect(
            guest.journal == [
                "root agent", "root agent", "as ana: /usr/bin/pkill -TERM -x Terminal", "press command+w",
                "root agent", "flush", "power off",
            ], "\(guest.journal)")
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
        let pressed = Guest()
        pressed.stops = false
        pressed.rootAgent.powerOffOutcome = .refused("shutdown failed (exit status: 1): it said nothing")

        let afterThePress = try #require(await failure(pressed))
        let failure = try #require(await failure(guest))

        #expect(failure.step == .finishing)
        #expect(failure.reason == "macOS did not shut down within 300 milliseconds of the guest agent's power/off")
        #expect(guest.stopRequests == 0, "an answered power/off gets no press after it")
        #expect(afterThePress.step == .finishing)
        #expect(
            afterThePress.reason
                == "macOS did not shut down within 300 milliseconds of the power button, pressed when the guest "
                + "agent's power/off failed: The guest agent could not carry out the request: shutdown failed (exit "
                + "status: 1): it said nothing")
    }

    // Nor the Finder window of the read before the request when Vision reads nothing then.
    @Test func aShutdownPastItsWaitShowsNoScreenWhenItCannotBeRead() async throws {
        let guest = Guest()
        guest.stops = false
        guest.unreadableOnceAsked = true

        let failure = try #require(await failure(guest))

        #expect(failure.step == .finishing)
        #expect(failure.screen.isEmpty, "\(failure.screen)")
        #expect(failure.description == failure.reason)
    }

    // The agent's error is the guest's: it goes into the log and the failure printable and within GuestText's limit.
    @Test func cutsTheGuestAgentsErrorToGuestText() async throws {
        let guest = Guest()
        guest.stops = false
        let said = "shutdown failed:\u{1B}]52;c;aGk=\u{07}\n" + String(repeating: "x", count: 4096)
        guest.rootAgent.powerOffOutcome = .refused(said)

        let failure = try #require(await failure(guest))

        let pressed = "The set-up presses the power button; power/off failed: "
        let logged = try #require(guest.logs.first { $0.hasPrefix(pressed) })
        let reported = try #require(failure.reason.components(separatedBy: "power/off failed: ").last)
        for text in [String(logged.dropFirst(pressed.count)), reported] {
            #expect(text.utf8.count <= GuestText.maximumLength, "\(text.utf8.count)")
            #expect(!GuestText.hasControlCharacters(text))
            #expect(
                text.hasPrefix("The guest agent could not carry out the request: shutdown failed:\\u{1b}]52;c;aGk="))
        }
        #expect(!GuestText.hasControlCharacters(failure.description))
    }

    // Not the Finder window of the read before the request, which cmd+w closed.
    @Test func aShutdownPastItsWaitShowsTheScreenAfterTheRequest() async throws {
        let guest = Guest()
        guest.stops = false
        guest.shownOnceAsked = "Shutting down"

        let failure = try #require(await failure(guest))

        #expect(failure.screen.contains("Shutting down"), "\(failure.screen)")
        #expect(!failure.screen.contains { $0.hasSuffix("Utilities") }, "\(failure.screen)")
        #expect(failure.description.hasSuffix("; the screen showed: \(failure.screen.joined(separator: " | "))"))
    }

    // As Linux's agent, or a macOS whose shutdown(8) failed: the press is the fallback, and the log says why.
    @Test func pressesThePowerButtonWhenPowerOffFails() async throws {
        let guest = Guest()
        guest.rootAgent.powerOffOutcome = .refused("shutdown failed (exit status: 1): it said nothing")

        try await guest.setUp().run(user: Self.user, password: Self.password)

        #expect(Array(guest.journal.suffix(2)) == ["flush", "request stop"])
        #expect(guest.rootAgent.powerOffs == 1 && guest.stopRequests == 1)
        #expect(
            guest.logs.contains {
                $0.hasPrefix("The set-up presses the power button; power/off failed: ")
                    && $0.contains("shutdown failed (exit status: 1): it said nothing")
            }, "\(guest.logs)")
    }

    // A press that throws because the machine stopped meanwhile is no failure.
    @Test func aPressThatMeetsAStoppedMachineEndsTheSetUp() async throws {
        let guest = Guest()
        guest.rootAgent.powerOffOutcome = .refused("shutdown failed (exit status: 1): it said nothing")
        guest.pressThrows = true

        try await guest.setUp().run(user: Self.user, password: Self.password)

        #expect(guest.rootAgent.powerOffs == 1 && guest.stopRequests == 1)
    }

    @Test func failsWhenThePowerButtonCannotBePressed() async throws {
        let guest = Guest()
        guest.stops = false
        guest.rootAgent.powerOffOutcome = .refused("shutdown failed (exit status: 1): it said nothing")
        guest.pressThrows = true

        let failure = try #require(await failure(guest))

        #expect(failure.step == .finishing)
        #expect(failure.reason == "macOS could not be asked to shut down: cannotRequestStop")
        #expect(guest.stopRequests == 1, "a machine that runs and is not held gets one press")
    }

    // The guest closed the agent's connection as it powered off, before the answer went out.
    @Test func pressesNothingOnceTheGuestPowersOffBeforeItAnswers() async throws {
        let guest = Guest()
        guest.rootAgent.powerOffOutcome = .powersOffUnanswered

        try await guest.setUp().run(user: Self.user, password: Self.password)

        #expect(guest.rootAgent.powerOffs == 1 && guest.stopRequests == 0)
        #expect(!guest.logs.contains { $0.contains("power button") }, "\(guest.logs)")
    }

    // The set-up's keys are positions on provisioning's layout, so the locale step comes after them, and before the
    // settle and the stop, so that the next login uses it (ADR-0125).
    @Test func runsGuestStepsAfterTerminalAndFinderBeforeTheSettle() async throws {
        let guest = Guest()
        let step = MacOSSetUp.GuestStep(name: "Setting the language") { [guest] agent in
            #expect(agent as? FakeGuestAgent === guest.rootAgent)
            guest.note("guest step")
        }

        try await guest.setUp().run(user: Self.user, password: Self.password, guestSteps: [step])

        #expect(
            Array(guest.journal.suffix(7)) == [
                "press command+q", "press command+w", "root agent", "guest step", "root agent", "flush", "power off",
            ], "\(guest.journal)")
        #expect(guest.steps.last == .finishing)
        #expect(
            guest.logs.contains("After Terminal and Finder's window, the set-up runs Setting the language."),
            "\(guest.logs)")
    }

    // launchd restarted the agent while Finder's window closed: the step gets the one the runner holds then.
    @Test func runsGuestStepsWithTheAgentAtTheStop() async throws {
        let guest = Guest()
        guest.restartsRootAgentAt = .press(MacOSSetUp.closeWindow)
        let stepped = Mutex<(any GuestAgent)?>(nil)
        let step = MacOSSetUp.GuestStep(name: "Setting the language") { agent in
            stepped.withLock { $0 = agent }
        }

        try await guest.setUp().run(user: Self.user, password: Self.password, guestSteps: [step])

        let restarted = try #require(guest.restartedRootAgent)
        #expect(stepped.withLock { $0 } as? FakeGuestAgent === restarted)
    }

    // The failure turns the machine off as `failed`; the set-up itself asks nothing to stop it.
    @Test func aFailedGuestStepAsksNothingToStop() async throws {
        let guest = Guest()
        let failing = MacOSSetUp.GuestStep(name: "Setting the layout") { _ in throw TestFailure() }

        let failure = try #require(await failure(guest, guestSteps: [failing]))

        #expect(failure.reason == "Setting the layout failed: simulated failure")
        #expect(failure.step == .finishing)
        #expect(guest.rootAgent.powerOffs == 0 && guest.stopRequests == 0)
        #expect(guest.rootAgent.diskFlushes == 0)
    }

    @Test func aFailedLocaleStepFailsNamingIt() async throws {
        let guest = Guest()
        let failing = MacOSSetUp.GuestStep(name: "Setting the language, region, time zone and keyboard") { agent in
            _ = try await agent.setLocale(FakeHostLocale.london)
        }
        guest.rootAgent.answerLocaleSetting(failure: .guestRequestFailed("systemsetup exit 1: Full Disk Access"))

        let failure = try #require(await failure(guest, guestSteps: [failing]))

        #expect(failure.reason.hasPrefix("Setting the language, region, time zone and keyboard failed: "))
        #expect(failure.reason.contains("Full Disk Access"), "\(failure.reason)")
        #expect(guest.rootAgent.localeSettings == [FakeHostLocale.london])
    }

    // A Resume whose agent answered at the start meets a guest an earlier run may have moved to Dvorak: cmd+w goes to
    // the key that gives w under Command there (ADR-0125).
    @Test func aResumeOnAnotherLayoutMapsItsKeys() async throws {
        let guest = Guest()
        guest.rootAgent.isReachable = true
        let map = MacKeyMapSamples.dvorak
        let close = try #require(map.shortcutKey(for: .w, command: true))

        try await guest.setUp(guestShortcuts: { keys, _ in
            keys.map { Keystroke(map.shortcutKey(for: $0.key, command: true) ?? $0.key, modifiers: $0.modifiers) }
        }).run(user: Self.user, password: Self.password)

        #expect(close != .w)
        #expect(guest.input == [.press(Keystroke(close, modifiers: [.command]))])
    }

    @Test func aResumeWithoutAMapPressesNothingAndEndsTerminal() async throws {
        let guest = Guest()
        guest.rootAgent.isReachable = true

        try await guest.setUp(guestShortcuts: { _, _ in nil }).run(user: Self.user, password: Self.password)

        #expect(guest.input.isEmpty)
        #expect(guest.journal.contains("as ana: /usr/bin/pkill -TERM -x Terminal"))
        #expect(guest.logs.contains { $0.contains("Finder's Utilities window may come back") }, "\(guest.logs)")
        #expect(guest.rootAgent.powerOffs == 1)
    }

    // launchd restarted the agent while Terminal quit: power/off goes to the one the runner holds then, as `vm stop`'s.
    @Test func shutsDownThroughTheAgentTheRunnerHoldsAtTheStop() async throws {
        let guest = Guest()
        guest.restartsRootAgentAt = .press(MacOSSetUp.quit)

        try await guest.setUp().run(user: Self.user, password: Self.password)

        let restarted = try #require(guest.restartedRootAgent)
        #expect(guest.rootAgent.powerOffs == 0 && guest.rootAgent.diskFlushes == 0)
        #expect(restarted.diskFlushes == 1 && restarted.powerOffs == 1)
        #expect(guest.stopRequests == 0)
        #expect(!guest.logs.contains { $0.contains("power button") }, "\(guest.logs)")
    }

    // The one it had then fails as a closed connection, and the press is the fallback.
    @Test func asksTheAgentItHadWhenNoneAnswersAtTheStop() async throws {
        let guest = Guest()
        guest.restartsRootAgentAt = .press(MacOSSetUp.quit)
        guest.restartedAgentAnswers = false

        try await guest.setUp().run(user: Self.user, password: Self.password)

        #expect(guest.rootAgent.powerOffs == 0 && guest.restartedRootAgent?.powerOffs == 0)
        #expect(guest.stopRequests == 1)
        #expect(
            guest.logs.contains {
                $0.hasPrefix("No guest agent answered before the shutdown; the set-up asks the one")
            },
            "\(guest.logs)")
        #expect(
            guest.logs.contains {
                $0.hasPrefix("The set-up presses the power button; power/off failed: ")
                    && $0.contains("The connection is closed.")
            }, "\(guest.logs)")
    }

    // A pause refuses the command at Terminal's prompt; the set-up waits past its budget, then types it once. The
    // set-up's clock moves only as the test moves it.
    @Test func waitsOutAPauseWithoutCountingIt() async throws {
        let clock = ManualClock()
        let guest = Guest(clock: clock)
        guest.holdsAt = .type(MacGuestTools.setUpCommand)
        var timing = Self.timing
        timing.budget = .seconds(2)
        timing.clock = clock
        let setUp = guest.running(timing)
        try await drive(clock, by: timing.screenPoll) { guest.isHeld }
        clock.advance(by: .milliseconds(2500))
        guest.resume()
        try await drive(clock, by: timing.screenPoll) { guest.hasEnded }
        try await setUp.value

        #expect(guest.heldTime > timing.budget)
        #expect(guest.typed == ["Terminal", MacGuestTools.setUpCommand])
        #expect(guest.readsWhileHeld == 0)
        #expect(guest.steps == [.startingMacOS, .installingGuestAgent, .finishing])
        #expect(guest.rootAgent.powerOffs == 1 && guest.stopRequests == 0)
    }

    @Test func reportsItsSteps() async throws {
        let guest = Guest()

        try await guest.setUp().run(user: Self.user, password: Self.password)

        #expect(guest.steps == [.startingMacOS, .installingGuestAgent, .finishing])
    }
}
