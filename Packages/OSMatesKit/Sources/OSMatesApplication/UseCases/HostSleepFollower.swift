import Foundation

// One per worker: holds its machine before the Mac sleeps, answers macOS once osmatesd has the machine's paused report
// or after `answerLimit`, and lets the machine go at the Mac's full wake (ADR-0109).
public actor HostSleepFollower {
    private let sleep: any HostSleep
    private let runner: VirtualMachineRunner
    private let answerLimit: Duration
    private let log: @Sendable (String) -> Void
    private var hold: Task<HostSleepHold, Never>?
    private var landed: HostSleepHold?
    private var asleepSince: (continuous: ContinuousClock.Instant, suspending: SuspendingClock.Instant)?

    // 5 s, not macOS's 30: a hold takes milliseconds, and macOS stops waiting for an app that answers late three times.
    public init(
        sleep: any HostSleep, runner: VirtualMachineRunner, answerLimit: Duration = .seconds(5),
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.sleep = sleep
        self.runner = runner
        self.answerLimit = answerLimit
        self.log = log
    }

    public func run() async {
        for await event in sleep.events {
            switch event {
            case .willSleep(let ready): await willSleep(ready)
            case .awake: await awoke()
            }
        }
    }

    // The answer never waits for a hold or a report that ignores cancellation: withDeadline leaves them in a task of
    // their own.
    private func willSleep(_ ready: @Sendable () -> Void) async {
        guard hold == nil else {
            ready()
            return log("Answered the Mac's sleep at once: the machine is held already")
        }
        let started = ContinuousClock.now
        asleepSince = (.now, .now)
        landed = nil
        let runner = runner
        let hold = Task { await runner.takeHostSleepHold() }
        self.hold = hold
        let outcome = try? await withDeadline(answerLimit) { [weak self] in
            let held = await hold.value
            await self?.land(held)
            if held == .held {
                await runner.reportHostSleep()
            }
            return held
        }
        ready()
        let milliseconds = Int((ContinuousClock.now - started) / .milliseconds(1))
        let result =
            switch outcome ?? landed {
            case .held?: outcome == nil ? "held, osmatesd has not taken the report" : "held"
            case .notHeld(let why)?: "not held: \(why)"
            case nil: "not held yet: the hold is still under way"
            }
        log("Answered the Mac's sleep after \(milliseconds) ms: \(result)")
    }

    // A wake under way that waits for the hold its sleep took, which tests look for.
    var waitsForHold: Bool {
        asleepSince == nil && hold != nil
    }

    private func land(_ held: HostSleepHold) {
        landed = held
    }

    // Once the hold was taken, never waiting for its report. A wake without a notice before it, as for a worker launched
    // during a dark wake, still sets the guest's clock.
    private func awoke() async {
        let since = asleepSince.take()
        _ = await hold?.value
        hold = nil
        await runner.hostAwoke()
        guard let since else {
            return log("The Mac woke; nothing was held")
        }
        let slept = (ContinuousClock.now - since.continuous) - (SuspendingClock.now - since.suspending)
        let seconds = Double(slept / .milliseconds(1)) / 1000
        log("The Mac woke after \(seconds.formatted(.number.precision(.fractionLength(1)))) s; released")
    }
}
