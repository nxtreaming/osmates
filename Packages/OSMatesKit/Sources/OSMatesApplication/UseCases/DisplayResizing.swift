import Foundation
import OSMatesDomain

// Changes a running machine's display one change at a time (ADR-0044). The display device announces the size and
// waits for the guest's driver to read it, the guest agent has Windows show it at the machine's scale, and then the
// display shows it. A request replaces one that waits, and one for what the machine already shows does nothing. What
// the driver or Windows cannot take yet waits: for the driver's next start, for the agent, or for a user's desktop.
actor DisplayResizing {
    struct Timing: Sendable {
        // How long Windows gets to set the mode and scale, and the display to show it after.
        var guestStep: Duration
        var shownWithin: Duration
        var pollInterval: Duration
        // Windows' welcome screen holds the screen for a moment after a sign-in; the agent step tries again that
        // often for that long.
        var desktopRetry: Duration
        var signInSettles: Duration

        init(
            guestStep: Duration = .seconds(10), shownWithin: Duration = .seconds(5),
            pollInterval: Duration = .milliseconds(20), desktopRetry: Duration = .milliseconds(250),
            signInSettles: Duration = .seconds(5)
        ) {
            self.guestStep = guestStep
            self.shownWithin = shownWithin
            self.pollInterval = pollInterval
            self.desktopRetry = desktopRetry
            self.signInSettles = signInSettles
        }
    }

    private enum Work {
        // The device, the guest and the display, for a new size or scale.
        case change(DisplaySpec)
        // The guest and the display again, for the size the device already has.
        case guestStep
    }

    private enum GuestStep {
        case done(GuestDisplayState)
        // The guest's system has no display/set, as Linux and macOS have not.
        case notNeeded
        // With what the agent said, when it refused.
        case waits(DisplayResizePending, agentSays: String? = nil)
        case failed(String)
    }

    private let machine: any RunningMachine
    private let engine: VirtualMachineEngineKind
    private let system: GuestOperatingSystem?
    private let agent: @Sendable () async -> (any GuestAgent)?
    private let placePointer: @Sendable (DisplaySpec) async -> Void
    private let log: @Sendable (String) -> Void
    private let timing: Timing

    private(set) var target: DisplaySpec
    private(set) var guestDisplay: GuestDisplayState?
    private var lastOutcome: DisplayResizeResult.Outcome?
    // Why the device's driver has not read the target yet.
    private var devicePending: String?
    private var guestWaits: DisplayResizePending?
    private var lastSignIn: ContinuousClock.Instant?
    private var queued: (work: Work, waiters: [CheckedContinuation<DisplayResizeResult, Never>])?
    private var isWorking = false
    // While the machine holds its guest neither its driver nor its agent answers, so a change waits as for the agent
    // and goes on once the guest runs (ADR-0046). `pauses` tells a step the pause cut from one that failed.
    private var isPaused = false
    private var pauses = 0

    init(
        machine: any RunningMachine, display: DisplaySpec, engine: VirtualMachineEngineKind,
        system: GuestOperatingSystem?, timing: Timing = Timing(),
        agent: @escaping @Sendable () async -> (any GuestAgent)?,
        placePointer: @escaping @Sendable (DisplaySpec) async -> Void,
        log: @escaping @Sendable (String) -> Void
    ) {
        self.machine = machine
        target = display
        self.engine = engine
        self.system = system
        self.timing = timing
        self.agent = agent
        self.placePointer = placePointer
        self.log = log
    }

    func validate(_ display: DisplaySpec) throws {
        try display.validate(engine: engine, system: system)
    }

    // A caller's request, of the display rule.
    func resize(to display: DisplaySpec) async -> DisplayResizeResult {
        if let result = await unchanged(display) { return result }
        return await withCheckedContinuation { enqueue(.change(display), waiter: $0) }
    }

    // The window's request, at the machine's scale; nobody waits for it.
    func windowAsks(width: Int, height: Int) async {
        let display = DisplaySpec.fitted(
            width: width, height: height, scale: target.scale, engine: engine, system: system)
        guard await unchanged(display) == nil else { return }
        enqueue(.change(display), waiter: nil)
    }

    // Whether a size of the rule that the display shows is the machine's: Windows owns the size it shows, the host its
    // scale. While a change works or waits, a size Windows shows on its own, as when a session starts, is not chosen.
    func guestShows(_ display: DisplaySpec) -> Bool {
        guard display != target else { return true }
        guard !isWorking, queued == nil, guestWaits == nil, devicePending == nil else { return false }
        log("The guest chose a display of \(display.width) x \(display.height).")
        target = display
        lastOutcome = .shown
        return true
    }

    // A change that waits does the guest step itself, and is newer than the target.
    func agentConnected() {
        guard devicePending != nil || guestWaits != nil else { return }
        if case .change? = queued?.work { return }
        enqueue(.change(target), waiter: nil)
    }

    func guestPaused() {
        isPaused = true
        pauses += 1
    }

    func guestResumed() {
        isPaused = false
        agentConnected()
    }

    // The session shows a user's desktop, as after a sign-in's welcome, an unlock or a prompt that closed.
    func desktopReturned() {
        guard guestWaits == .noDesktop, !isWorking, queued == nil else { return }
        enqueue(.guestStep, waiter: nil)
    }

    // Every account gets the machine's scale; one that has it sees nothing change.
    func userSignedIn() {
        lastSignIn = .now
        enqueue(.guestStep, waiter: nil)
    }

    private func unchanged(_ display: DisplaySpec) async -> DisplayResizeResult? {
        guard !isWorking, queued == nil, display == target, lastOutcome == .shown, guestWaits == nil,
            let state = try? await machine.displayState(), state.width == display.width,
            state.height == display.height
        else { return nil }
        return DisplayResizeResult(display: display, outcome: .shown, guest: guestDisplay)
    }

    private func enqueue(_ work: Work, waiter: CheckedContinuation<DisplayResizeResult, Never>?) {
        var waiters = waiter.map { [$0] } ?? []
        if let queued {
            switch (queued.work, work) {
            case (.change(let earlier), .change(let later)):
                let replaced = DisplayResizeResult(
                    display: earlier,
                    outcome: .failed(reason: "A later request for \(later.width) x \(later.height) replaced it."))
                for waiter in queued.waiters {
                    waiter.resume(returning: replaced)
                }
            case (.change, .guestStep):
                // The change that waits takes the guest step too.
                return
            case (.guestStep, _):
                waiters += queued.waiters
            }
        }
        queued = (work, waiters)
        guard !isWorking else { return }
        isWorking = true
        Task { await drain() }
    }

    private func drain() async {
        while let next = queued {
            queued = nil
            let result =
                switch next.work {
                case .change(let display): await change(to: display)
                case .guestStep: await guestStepAgain()
                }
            lastOutcome = result.outcome
            for waiter in next.waiters {
                waiter.resume(returning: result)
            }
        }
        isWorking = false
    }

    // A change that fails leaves the target as it was: the window's requests take its scale.
    private func change(to display: DisplaySpec) async -> DisplayResizeResult {
        let previous = target
        target = display
        let result = await deviceAndGuest(display)
        if case .failed = result.outcome {
            target = previous
        }
        return result
    }

    private func deviceAndGuest(_ display: DisplaySpec) async -> DisplayResizeResult {
        guard !isPaused else {
            guestWaits = .noAgent
            return finish(display, .pending(reason: .noAgent), steps: ["the guest is paused"])
        }
        let started = ContinuousClock.now
        let pauses = self.pauses
        let before = try? await machine.displayState()
        let device: DisplayDeviceResult
        do {
            device = try await machine.resizeDisplay(to: display)
        } catch {
            devicePending = nil
            return finish(display, .failed(reason: String(describing: error)), steps: ["the device failed"])
        }
        let deviceStep = "the device \(Self.describe(device)) in \(Self.elapsed(since: started))"
        switch device {
        case .failed(let reason):
            devicePending = nil
            return finish(display, .failed(reason: reason), steps: [deviceStep])
        case .pending where pauses != self.pauses:
            // A held guest's driver reads nothing; the change goes on once the guest runs.
            devicePending = nil
            guestWaits = .noAgent
            return finish(display, .pending(reason: .noAgent), steps: [deviceStep, "the guest is paused"])
        case .pending(let reason):
            // Windows cannot show a mode its driver does not list yet; the agent step waits for the driver's start.
            devicePending = reason
            guestWaits = nil
            return finish(display, .pending(reason: .noDriver(reason: reason)), steps: [deviceStep])
        case .acknowledged:
            devicePending = nil
            return await completeInGuest(display, from: before, steps: [deviceStep])
        }
    }

    private func guestStepAgain() async -> DisplayResizeResult {
        let display = target
        let before = try? await machine.displayState()
        if let reason = devicePending {
            return DisplayResizeResult(
                display: display, outcome: .pending(reason: .noDriver(reason: reason)), guest: guestDisplay)
        }
        return await completeInGuest(display, from: before, steps: [], desktopShows: true)
    }

    // `before` is what the display showed when the work began.
    private func completeInGuest(
        _ display: DisplaySpec, from before: DisplayState?, steps: [String], desktopShows: Bool = false
    ) async -> DisplayResizeResult {
        var steps = steps
        let started = ContinuousClock.now
        let (guest, tries, refusals) = await guestStep(display, desktopShows: desktopShows)
        let retried = tries > 1 ? " and \(tries) tries" : ""
        let refused = refusals.isEmpty ? "" : " (refused: \(refusals.joined(separator: ", then ")))"
        switch guest {
        case .done:
            steps.append("display/set in \(Self.elapsed(since: started))\(retried)\(refused)")
        case .notNeeded:
            break
        case .waits(let reason, _):
            steps.append("the guest waits\(tries > 1 ? " after \(tries) tries" : "")\(refused)")
            return finish(display, .pending(reason: reason), steps: steps)
        case .failed(let reason):
            steps.append("display/set failed after \(Self.elapsed(since: started))\(retried)\(refused)")
            return finish(display, .failed(reason: reason), steps: steps)
        }
        let shownStarted = ContinuousClock.now
        let pauses = self.pauses
        let other = await shownInstead(of: display)
        if other != nil, pauses != self.pauses {
            // The guest was held before its display showed the size; the change goes on once it runs.
            guestWaits = .noAgent
            steps.append("the guest is paused")
            return finish(display, .pending(reason: .noAgent), steps: steps)
        }
        guard let shown = other else {
            steps.append("shown in \(Self.elapsed(since: shownStarted))")
            // Windows moves its pointer when its mode changes, after the GPU shows the size.
            if before.map({ ($0.width, $0.height) != (display.width, display.height) }) ?? true {
                await placePointer(display)
            }
            return finish(display, .shown, steps: steps)
        }
        let reason =
            if case .notNeeded = guest {
                "The guest keeps its \(shown.width) x \(shown.height) mode: its system chooses the mode itself."
            } else {
                "Windows set the mode, but the display still shows \(shown.width) x \(shown.height)."
            }
        return finish(display, .failed(reason: reason), steps: steps)
    }

    // `desktopShows` when the session reports a user's desktop. Windows refuses the mode while its welcome screen
    // still shows after a sign-in, which the agent answers as nobody's desktop; soon after a sign-in the step tries
    // again rather than at the session's next poll. A newer request goes first.
    private func guestStep(_ display: DisplaySpec, desktopShows: Bool) async
        -> (step: GuestStep, tries: Int, refusals: [String])
    {
        var tries = 1
        var refusals: [String] = []
        while true {
            let step = await setDisplay(display)
            if case .waits(_, let said?) = step, refusals.last != said {
                refusals.append(said)
            }
            guard desktopShows, case .waits(.noDesktop, _) = step, queued == nil,
                let lastSignIn, ContinuousClock.now - lastSignIn < timing.signInSettles
            else { return (step, tries, refusals) }
            try? await Task.sleep(for: timing.desktopRetry)
            tries += 1
        }
    }

    private func setDisplay(_ display: DisplaySpec) async -> GuestStep {
        guard !isPaused, let agent = await agent() else {
            guestWaits = .noAgent
            return .waits(.noAgent)
        }
        let pauses = self.pauses
        do {
            let state = try await VirtualMachineRunner.withTimeout(timing.guestStep) {
                try await agent.setDisplay(display)
            }
            guestDisplay = state
            guestWaits = nil
            return .done(state)
        } catch ServiceError.guestFeatureUnavailable {
            guestWaits = nil
            return .notNeeded
        } catch ServiceError.guestNotSignedIn(_, let reason) {
            guestWaits = .noDesktop
            return .waits(.noDesktop, agentSays: reason)
        } catch ServiceError.guestAgentUnavailable(let reason) where agent.isConnected && pauses == self.pauses {
            // The agent is there and did not answer in time; a wait for an agent would never end.
            guestWaits = nil
            return .failed(reason)
        } catch ServiceError.guestAgentUnavailable {
            guestWaits = .noAgent
            return .waits(.noAgent)
        } catch {
            guestWaits = nil
            return .failed(String(describing: error))
        }
    }

    // Nil once the display shows it, or what it shows instead when the time is up.
    private func shownInstead(of display: DisplaySpec) async -> DisplayState? {
        let deadline = ContinuousClock.now + timing.shownWithin
        var last: DisplayState?
        while true {
            if let state = try? await machine.displayState() {
                if state.width == display.width, state.height == display.height { return nil }
                last = state
            }
            guard ContinuousClock.now < deadline else { return last }
            try? await Task.sleep(for: timing.pollInterval)
        }
    }

    private func finish(_ display: DisplaySpec, _ outcome: DisplayResizeResult.Outcome, steps: [String])
        -> DisplayResizeResult
    {
        let result = DisplayResizeResult(display: display, outcome: outcome, guest: guestDisplay)
        log(
            "Display \(display.width) x \(display.height) at scale \(display.scale): \(steps.joined(separator: "; ")). "
                + result.verification.description)
        return result
    }

    private static func describe(_ result: DisplayDeviceResult) -> String {
        switch result {
        case .acknowledged: "had its driver's acknowledgement"
        case .pending: "waits for its driver"
        case .failed: "failed"
        }
    }

    private static func elapsed(since start: ContinuousClock.Instant) -> String {
        let (seconds, attoseconds) = (ContinuousClock.now - start).components
        return "\(seconds * 1000 + attoseconds / 1_000_000_000_000_000) ms"
    }
}
