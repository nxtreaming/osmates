import Foundation
import OSMatesDomain

// A macOS creation's set-up boot, in its worker (ADR-0080). Each key waits until the menu bar shows the app it is for.
public struct MacOSSetUp: Sendable {
    public struct Timing: Sendable {
        // From the boot to the shutdown, on the suspending clock less the host's holds; each wait ends with it.
        public var budget: Duration
        public var screenPoll: Duration
        public var utilitiesWait: Duration
        public var appWait: Duration
        public var promptWait: Duration
        // How long an agent that answers already has, as after a Resume past the installation.
        public var agentProbe: Duration
        public var setUpAgentWait: Duration
        public var setUpAgentRetry: Duration
        public var installerLimit: Duration
        // How long the package's agent has to answer on port 1023.
        public var agentWait: Duration
        // How long Finder has to save its windows once Utilities closed: power/off ends macOS without a logout, and
        // the next login shows what Finder saved last.
        public var settle: Duration
        public var stopWait: Duration
        // The bytes of each of the installer's streams a failure keeps, from their end.
        public var outputKept: Int
        // The clock every wait counts on; the machine's runner gives its own (ADR-0109).
        public var clock: any Clock<Duration>

        public init(
            budget: Duration = .seconds(15 * 60), screenPoll: Duration = .seconds(2),
            utilitiesWait: Duration = .seconds(30), appWait: Duration = .seconds(60),
            promptWait: Duration = .seconds(60), agentProbe: Duration = .seconds(5),
            setUpAgentWait: Duration = .seconds(60), setUpAgentRetry: Duration = .seconds(1),
            installerLimit: Duration = .seconds(5 * 60), agentWait: Duration = .seconds(60),
            settle: Duration = .seconds(20), stopWait: Duration = .seconds(2 * 60), outputKept: Int = 4096,
            clock: any Clock<Duration> = SuspendingClock()
        ) {
            self.budget = budget
            self.screenPoll = screenPoll
            self.utilitiesWait = utilitiesWait
            self.appWait = appWait
            self.promptWait = promptWait
            self.agentProbe = agentProbe
            self.setUpAgentWait = setUpAgentWait
            self.setUpAgentRetry = setUpAgentRetry
            self.installerLimit = installerLimit
            self.agentWait = agentWait
            self.settle = settle
            self.stopWait = stopWait
            self.outputKept = outputKept
            self.clock = clock
        }
    }

    // The height places the menu bar, the top 4 %.
    public struct Screen: Sendable {
        public var lines: [ScreenText]
        public var height: Int

        public init(lines: [ScreenText], height: Int) {
            self.lines = lines
            self.height = height
        }
    }

    // Runs after the set-up's keys, which are positions that a new layout would move, and before the stop, so that the
    // next login uses what it sets (ADR-0125).
    public struct GuestStep: Sendable {
        public var name: String
        public var run: @Sendable (any GuestAgent) async throws -> Void

        public init(name: String, run: @escaping @Sendable (any GuestAgent) async throws -> Void) {
            self.name = name
            self.run = run
        }
    }

    public var timing: Timing
    // Nil when the screen could not be read.
    public var readScreen: @Sendable () async -> Screen?
    public var perform: @Sendable ([InputAction]) async throws -> Void
    public var connectSetUpAgent: @Sendable () async throws -> GuestAgentConnection
    // The root agent of the app's build, within the wait given.
    public var guestAgent: @Sendable (Duration) async throws -> any GuestAgent
    // The machine's power button, only when the agent's power/off fails: macOS guests can ignore it (ADR-0073).
    public var requestStop: @Sendable () async throws -> Void
    public var isStopped: @Sendable () async -> Bool
    // Paused, or held for a snapshot: the set-up waits, and no wait counts the time (ADR-0046).
    public var isHeld: @Sendable () async -> Bool
    // All the time the host held the machine, which only grows.
    public var heldTime: @Sendable () async -> Duration
    public var reportStep: @Sendable (CreationStep) async -> Void
    // On a Resume whose agent answers at the start, an earlier run may have set another layout: the keys to press for
    // these shortcuts there, nil when its layout cannot be read or mapped (ADR-0125).
    public var guestShortcuts: @Sendable ([Keystroke], any GuestAgent) async -> [Keystroke]?
    public var log: @Sendable (String) -> Void

    public init(
        timing: Timing = Timing(),
        readScreen: @escaping @Sendable () async -> Screen?,
        perform: @escaping @Sendable ([InputAction]) async throws -> Void,
        connectSetUpAgent: @escaping @Sendable () async throws -> GuestAgentConnection,
        guestAgent: @escaping @Sendable (Duration) async throws -> any GuestAgent,
        requestStop: @escaping @Sendable () async throws -> Void,
        isStopped: @escaping @Sendable () async -> Bool,
        isHeld: @escaping @Sendable () async -> Bool,
        heldTime: @escaping @Sendable () async -> Duration,
        reportStep: @escaping @Sendable (CreationStep) async -> Void,
        guestShortcuts: @escaping @Sendable ([Keystroke], any GuestAgent) async -> [Keystroke]? = { keys, _ in keys },
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.timing = timing
        self.readScreen = readScreen
        self.perform = perform
        self.connectSetUpAgent = connectSetUpAgent
        self.guestAgent = guestAgent
        self.requestStop = requestStop
        self.isStopped = isStopped
        self.isHeld = isHeld
        self.heldTime = heldTime
        self.reportStep = reportStep
        self.guestShortcuts = guestShortcuts
        self.log = log
    }

    // Finder's Go > Utilities, File > Open, Quit and Close Window.
    public static let goToUtilities = Keystroke(.u, modifiers: [.shift, .command])
    public static let open = Keystroke(.o, modifiers: [.command])
    public static let quit = Keystroke(.q, modifiers: [.command])
    public static let closeWindow = Keystroke(.w, modifiers: [.command])

    // Throws MacOSSetUpFailure, or CancellationError once the machine stops otherwise.
    public func run(user: String, password: String, guestSteps: [GuestStep] = []) async throws {
        var run = await Run(setUp: self, user: user)
        try await run.start(password: password, guestSteps: guestSteps)
    }
}

// What failed, at which step, and what the screen showed last; never the password.
public struct MacOSSetUpFailure: Error, Equatable, CustomStringConvertible {
    public var step: CreationStep
    public var reason: String
    public var screen: [String]

    public init(step: CreationStep, reason: String, screen: [String] = []) {
        self.step = step
        self.reason = reason
        self.screen = screen
    }

    public var description: String {
        let shown = screen.isEmpty ? "" : "; the screen showed: \(screen.joined(separator: " | "))"
        return Self.printable("\(reason)\(shown)")
    }

    // The guest's text with its control characters as spaces, whole: the installer's output is bounded already.
    static func printable(_ text: String) -> String {
        String(
            text.map { character in
                character.unicodeScalars.contains { $0.properties.generalCategory == .control } ? " " : character
            })
    }
}

extension MacOSSetUp {
    // Every instant is on the timing's clock less the host's holds, so that a hold takes nothing from a wait.
    private struct Run {
        let setUp: MacOSSetUp
        let user: String
        let clockNow: @Sendable () -> SuspendingClock.Instant
        let ends: SuspendingClock.Instant
        var step = CreationStep.startingMacOS
        var screen: Screen?

        init(setUp: MacOSSetUp, user: String) async {
            self.setUp = setUp
            self.user = user
            clockNow = suspendingInstants(on: setUp.timing.clock)
            ends = clockNow() - (await setUp.heldTime()) + setUp.timing.budget
        }

        var timing: Timing { setUp.timing }

        mutating func start(password: String, guestSteps: [GuestStep]) async throws {
            await report(.startingMacOS)
            try await waitFor("Finder", within: timing.budget, failing: "macOS did not show Finder's desktop")
            if let agent = try? await waiting(min(timing.agentProbe, await left()), for: setUp.guestAgent) {
                setUp.log("The guest agent answers already; the set-up goes on to its end.")
                return try await finish(with: agent, guestSteps, resumed: true)
            }
            await report(.installingGuestAgent)
            try await press(MacOSSetUp.goToUtilities, for: "Finder")
            try await waitForLine("Utilities", within: timing.utilitiesWait, failing: "Finder did not open Utilities")
            try await type("Terminal", for: "Finder")
            try await press(MacOSSetUp.open, for: "Finder")
            try await waitFor("Terminal", within: timing.appWait, failing: "Terminal did not open")
            try await waitForPrompt()
            try await type(MacGuestTools.setUpCommand, for: "Terminal")
            let setUpAgent = try await connectSetUpAgent()
            try await install(through: setUpAgent, password: password)
            let agent = try await rootAgent()
            try await finish(with: agent, guestSteps, resumed: false)
        }

        // The keys go first, on provisioning's layout, and the guest steps after them; a Resume asks the guest's layout,
        // which an earlier run's step may have changed.
        private mutating func finish(with agent: any GuestAgent, _ guestSteps: [GuestStep], resumed: Bool) async throws
        {
            await report(.finishing)
            var pressed: [Keystroke]? = [MacOSSetUp.quit, MacOSSetUp.closeWindow]
            if resumed, let keys = pressed {
                pressed = await setUp.guestShortcuts(keys, agent)
            }
            if pressed == nil {
                setUp.log(
                    "The guest's keyboard layout cannot be read or mapped; the set-up presses neither cmd+q nor cmd+w.")
            }
            try await quitTerminal(else: agent, pressing: pressed?.first)
            try await closeFinderWindow(pressing: pressed?.last)
            if !guestSteps.isEmpty {
                let current = try await agentAtTheStop(else: agent)
                for guestStep in guestSteps {
                    try await waitOutHold()
                    // The suites read the step's place in the set-up from this line.
                    setUp.log("After Terminal and Finder's window, the set-up runs \(guestStep.name).")
                    do {
                        try await guestStep.run(current)
                    } catch let cancelled as CancellationError {
                        throw cancelled
                    } catch {
                        throw failure("\(guestStep.name) failed: \(GuestText.printable(String(describing: error)))")
                    }
                }
            }
            try await settle()
            let current = try await agentAtTheStop(else: agent)
            do {
                try await current.flushDisks()
            } catch {
                setUp.log("The guest agent did not flush the guest's disks before the shutdown: \(error)")
            }
            guard let request = try await shutDown(through: current) else { return }
            let stopped = await now() + timing.stopWait
            while await !setUp.isStopped() {
                guard await now() < stopped else {
                    try await waitOutHold()
                    // A screen that cannot be read now shows none, not the one from before the request.
                    screen = await setUp.readScreen()
                    throw failure("macOS did not shut down within \(timing.stopWait.spoken) of \(request)")
                }
                try await timing.clock.sleep(for: .milliseconds(250))
            }
        }

        // As `vm stop`, the agent the runner holds now: launchd may have restarted the one of the proof since.
        private func agentAtTheStop(else held: any GuestAgent) async throws -> any GuestAgent {
            do {
                return try await waiting(min(timing.agentProbe, await left()), for: setUp.guestAgent)
            } catch let cancelled as CancellationError {
                throw cancelled
            } catch {
                setUp.log("No guest agent answered before the shutdown; the set-up asks the one it had: \(error)")
                return held
            }
        }

        // As `vm stop` (ADR-0073). Returns what asked macOS to shut down, or nil once the machine has stopped.
        private func shutDown(through agent: any GuestAgent) async throws -> String? {
            try await waitOutHold()
            let reason: String
            do {
                try await agent.powerOff()
                return "the guest agent's power/off"
            } catch let cancelled as CancellationError {
                throw cancelled
            } catch {
                // The guest can close the agent's connection as it powers off, before the answer goes out.
                guard await !setUp.isStopped() else { return nil }
                reason = GuestText.printable(String(describing: error))
            }
            setUp.log("The set-up presses the power button; power/off failed: \(reason)")
            try await pressPowerButton()
            return "the power button, pressed when the guest agent's power/off failed: \(reason)"
        }

        // A Terminal still running at the shutdown opens again at the next login; only a read that it left spares pkill.
        private mutating func quitTerminal(else held: any GuestAgent, pressing quit: Keystroke?) async throws {
            try await waitOutHold()
            let inFront = await read().flatMap(Self.front(of:))?.hasPrefix("Terminal") == true
            if inFront, let quit {
                do {
                    try await perform([.press(quit)])
                    if try await leaves("Terminal") { return }
                    setUp.log("Terminal did not quit; the set-up ends it as \(user).")
                } catch let failure as MacOSSetUpFailure {
                    setUp.log("Terminal was not asked to quit: \(failure.reason); the set-up ends it as \(user).")
                }
            } else if inFront {
                setUp.log("Terminal is in front; the set-up ends it as \(user).")
            } else {
                setUp.log("The menu bar does not show Terminal; the set-up ends any Terminal as \(user).")
            }
            try await endTerminal(through: try await agentAtTheStop(else: held))
            guard inFront, try await !leaves("Terminal") else { return }
            setUp.log("Terminal is still in front after it was ended; the screen shows: \(shown)")
        }

        // SIGTERM as the account, which also ends a Terminal that answered cmd+q with a sheet.
        private func endTerminal(through agent: any GuestAgent) async throws {
            let request = GuestProcessRequest(
                ["/usr/bin/pkill", "-TERM", "-x", "Terminal"], user: user, timeout: timing.appWait)
            do {
                let started = try await agent.startProcess(request, id: GuestProcessID.makeProcess(), again: false)
                let channel = AgentProcessChannel(agent: agent, process: started.process)
                let limit = min(await left(), timing.appWait + .seconds(5))
                let state = try await withDeadline(limit, on: timing.clock, standingStill: setUp.heldTime) {
                    try await channel.waitForExit()
                }
                await channel.releaseWhenAnswered()
                // pkill exits with 1 when no process matched: Terminal quit meanwhile.
                guard state.exitCode == 0 || state.exitCode == 1 else {
                    let ended = state.exitCode.map { "it exited with \($0)" } ?? "it did not finish"
                    return setUp.log("pkill could not end Terminal: \(ended)")
                }
            } catch let cancelled as CancellationError {
                throw cancelled
            } catch {
                setUp.log("The guest agent could not end Terminal: \(GuestText.printable(String(describing: error)))")
            }
        }

        // Go > Utilities left a Finder window, which the next login would show again; with none, cmd+w does nothing.
        private mutating func closeFinderWindow(pressing close: Keystroke?) async throws {
            guard let close else {
                return setUp.log("Finder's Utilities window may come back at the next login.")
            }
            for _ in 1...2 {
                do {
                    try await press(close, for: "Finder")
                } catch let failure as MacOSSetUpFailure {
                    return setUp.log("Finder's window stays open: \(failure.reason)")
                }
                if try await clears("Utilities") { return }
            }
            setUp.log("Finder's Utilities window stays open; the screen shows: \(shown)")
        }

        // Within appWait and the budget, whether a read of the menu bar names an app other than `app`.
        private mutating func leaves(_ app: String) async throws -> Bool {
            try await shows(until: deadline(within: timing.appWait)) { screen in
                Self.front(of: screen).map { !$0.hasPrefix(app) } ?? false
            }
        }

        // Within appWait and the budget, whether no line ends in `title` any more, also where Vision joins the title
        // to a word.
        private mutating func clears(_ title: String) async throws -> Bool {
            try await shows(until: deadline(within: timing.appWait)) { screen in
                !MacScreenText.withoutIcons(screen.lines).contains { $0.text.hasSuffix(title) }
            }
        }

        // Finder saves its windows some seconds after one closed (ADR-0080 point 10); a hold stops the time.
        private func settle() async throws {
            let ends = await deadline(within: timing.settle)
            while true {
                try await waitOutHold()
                let left = ends - (await now())
                guard left > .zero else { return }
                try await timing.clock.sleep(for: min(left, timing.screenPoll))
            }
        }

        private var lastLines: [String] {
            screen.map { MacScreenText.withoutIcons($0.lines).prefix(20).map(\.text) } ?? []
        }

        private var shown: String {
            let lines = lastLines
            return lines.isEmpty ? "nothing" : MacOSSetUpFailure.printable(lines.joined(separator: " | "))
        }

        // The power button does nothing while the machine is paused.
        private func pressPowerButton() async throws {
            while true {
                try await waitOutHold()
                do {
                    return try await setUp.requestStop()
                } catch {
                    if await setUp.isStopped() { return }
                    guard await setUp.isHeld() else { throw failure("macOS could not be asked to shut down: \(error)") }
                }
            }
        }

        private mutating func connectSetUpAgent() async throws -> (
            agent: any GuestAgent, updater: any GuestAgentUpdater
        ) {
            let ends = await deadline(within: timing.setUpAgentWait)
            var problem = "nothing listened"
            while true {
                try await waitOutHold()
                do {
                    let connection = try await setUp.connectSetUpAgent()
                    guard let agent = connection.agent else {
                        connection.updater.close()
                        throw failure("The set-up agent on vsock port 1024 does not speak the host's protocol")
                    }
                    return (agent, connection.updater)
                } catch let failure as MacOSSetUpFailure {
                    throw failure
                } catch {
                    problem = String(describing: error)
                }
                guard await now() + timing.setUpAgentRetry < ends else { break }
                try await timing.clock.sleep(for: timing.setUpAgentRetry)
            }
            _ = await read()
            throw failure(
                "The set-up agent did not listen on vsock port 1024 within \(timing.setUpAgentWait.spoken) "
                    + "(\(problem))")
        }

        // The set-up agent exits once its connection closes, and Terminal's shell with it.
        private mutating func install(
            through setUpAgent: (agent: any GuestAgent, updater: any GuestAgentUpdater), password: String
        ) async throws {
            defer { setUpAgent.updater.close() }
            let agent = setUpAgent.agent
            let request = GuestProcessRequest(
                MacGuestTools.installArguments, takesInput: true, timeout: timing.installerLimit)
            let kept = timing.outputKept
            let outcome: (state: GuestProcessState, output: String)
            do {
                let started = try await agent.startProcess(request, id: GuestProcessID.makeProcess(), again: false)
                let channel = AgentProcessChannel(agent: agent, process: started.process)
                let limit = min(await left(), timing.installerLimit + .seconds(30))
                outcome = try await withDeadline(limit, on: timing.clock, standingStill: setUp.heldTime) {
                    async let output = Self.tail(of: .standardOutput, channel, keeping: kept)
                    async let errors = Self.tail(of: .standardError, channel, keeping: kept)
                    var pending: Data? = Data((password + "\n").utf8)
                    try await channel.sendInput {
                        defer { pending = nil }
                        return pending
                    }
                    let state = try await channel.waitForExit()
                    let text = [try await output, try await errors].filter { !$0.isEmpty }.joined(separator: " ")
                    try? await channel.release()
                    return (state, text)
                }
            } catch {
                throw failure("The installer could not run through the set-up agent: \(error)")
            }
            let output = outcome.output.replacingOccurrences(of: password, with: "•••")
            guard outcome.state.exitCode == 0 else {
                let ended =
                    outcome.state.timedOut
                    ? "did not finish within \(timing.installerLimit.spoken)"
                    : outcome.state.exitCode.map { "exited with \($0)" }
                        ?? "ended by signal \(outcome.state.signal ?? 0)"
                throw failure("The installer \(ended): \(output)")
            }
            setUp.log("OSMates Agent.pkg is installed: \(MacOSSetUpFailure.printable(output))")
        }

        private static func tail(of stream: GuestOutputStream, _ channel: AgentProcessChannel, keeping limit: Int)
            async throws -> String
        {
            var kept = Data()
            try await channel.receiveOutput(stream) { data in
                kept.append(data)
                if kept.count > limit {
                    kept.removeFirst(kept.count - limit)
                }
            }
            return String(decoding: kept, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Only root listens on port 1023 and vsock reaches only this machine, so the answer is the proof.
        private mutating func rootAgent() async throws -> any GuestAgent {
            do {
                return try await waiting(min(await left(), timing.agentWait), for: setUp.guestAgent)
            } catch {
                throw failure(
                    "The guest agent did not answer on vsock port 1023 within \(timing.agentWait.spoken) of its "
                        + "installation: \(error)")
            }
        }

        private mutating func press(_ keystroke: Keystroke, for app: String) async throws {
            try await waitFor(app, within: timing.appWait, failing: "\(keystroke) is for \(app)")
            try await perform([.press(keystroke)])
        }

        private mutating func type(_ text: String, for app: String) async throws {
            try await waitFor(app, within: timing.appWait, failing: "Typing is for \(app)")
            try await perform([.type(text)])
        }

        // A hold that began after the check refuses the input before any of it goes, so it goes once the hold ends.
        private func perform(_ actions: [InputAction]) async throws {
            while true {
                try await waitOutHold()
                do {
                    return try await setUp.perform(actions)
                } catch ServiceError.machinePaused {
                    continue
                } catch {
                    throw failure("The keyboard did not take the input: \(error)")
                }
            }
        }

        // `body` gets what is left of `wait`, and again once a hold that took from it ends.
        private func waiting<Result>(_ wait: Duration, for body: (Duration) async throws -> Result) async throws
            -> Result
        {
            let ends = await now() + wait
            while true {
                try await waitOutHold()
                let held = await setUp.heldTime()
                do {
                    return try await body(max(.zero, ends - (await now())))
                } catch {
                    guard !(error is CancellationError), await setUp.heldTime() > held, await now() < ends else {
                        throw error
                    }
                }
            }
        }

        private func waitOutHold() async throws {
            guard await setUp.isHeld() else { return }
            setUp.log("The machine is held; the set-up waits until it runs again.")
            while await setUp.isHeld() {
                try await timing.clock.sleep(for: timing.screenPoll)
            }
            setUp.log("The machine runs again; the set-up goes on.")
        }

        private mutating func waitFor(_ app: String, within wait: Duration, failing reason: String) async throws {
            try await poll(
                within: wait, until: { Self.front(of: $0)?.hasPrefix(app) == true },
                failing: { front in "\(reason), and the menu bar shows \(front ?? "nothing")" })
        }

        private mutating func waitForLine(_ text: String, within wait: Duration, failing reason: String) async throws {
            try await poll(
                within: wait, until: { MacScreenText.withoutIcons($0.lines).contains { $0.text == text } },
                failing: { _ in reason })
        }

        // Typing before the prompt is lost.
        private mutating func waitForPrompt() async throws {
            let (user, wait) = (user, timing.promptWait)
            try await poll(
                within: wait, until: { MacScreenText.showsPrompt(of: user, in: MacScreenText.withoutIcons($0.lines)) },
                failing: { _ in "Terminal did not show the prompt of \(user) within \(wait.spoken)" })
        }

        private mutating func poll(
            within wait: Duration, until isShown: (Screen) -> Bool, failing reason: (String?) -> String
        ) async throws {
            let ends = await deadline(within: wait)
            guard try await !shows(until: ends, isShown) else { return }
            let front = screen.flatMap(Self.front(of:))
            let instant = await now()
            throw failure(
                instant >= self.ends || ends == self.ends
                    ? "\(reason(front)); the set-up ran out of its \(timing.budget.spoken)"
                    : reason(front))
        }

        // Reads the screen until a read passes `isShown`, or false once the next read would come after `ends`.
        private mutating func shows(until ends: SuspendingClock.Instant, _ isShown: (Screen) -> Bool) async throws
            -> Bool
        {
            while true {
                try await waitOutHold()
                if let screen = await read(), isShown(screen) { return true }
                guard await now() + timing.screenPoll < ends else { return false }
                try await timing.clock.sleep(for: timing.screenPoll)
            }
        }

        private func deadline(within wait: Duration) async -> SuspendingClock.Instant {
            min(self.ends, await now() + wait)
        }

        private mutating func read() async -> Screen? {
            let read = await setUp.readScreen()
            if let read {
                screen = read
            }
            return read
        }

        private static func front(of screen: Screen) -> String? {
            MacScreenText.frontmostApp(in: screen.lines, height: screen.height)
        }

        private mutating func report(_ step: CreationStep) async {
            self.step = step
            await setUp.reportStep(step)
        }

        private func now() async -> SuspendingClock.Instant {
            clockNow() - (await setUp.heldTime())
        }

        private func left() async -> Duration {
            max(.zero, ends - (await now()))
        }

        private func failure(_ reason: String) -> MacOSSetUpFailure {
            MacOSSetUpFailure(step: step, reason: reason, screen: lastLines)
        }
    }
}
