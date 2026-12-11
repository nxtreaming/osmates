import Foundation
import OSMatesDomain

public enum HostSleepHold: Sendable, Equatable {
    case held
    // Why the guest runs into the sleep.
    case notHeld(String)
}

// The Mac's sleep: the hold the worker takes for it, the report osmatesd has before macOS is answered, and what a full
// wake does (ADR-0109).
struct RunnerHostSleep {
    // Asked of the machine and not let go since.
    var isHeld = false
    // The guest's network when the hold was taken.
    var networkBefore: GuestNetwork?
    // enterPause numbers its changes; the last one whose report returned.
    var pauseChanges = 0
    var answeredPauseChanges = 0
    var reportWaiters: [CheckedContinuation<Void, Never>] = []
    // The pauses for the Mac's sleep, each from its own start to its end, however late a loop sees them.
    private var sleptBefore = Duration.zero
    private var asleepSince: SuspendingClock.Instant?

    mutating func paused(_ reason: PauseReason?, at now: SuspendingClock.Instant) {
        if reason == .hostAsleep {
            asleepSince = asleepSince ?? now
        } else if let since = asleepSince {
            sleptBefore += now - since
            asleepSince = nil
        }
    }

    // All the time the guest was paused for the Mac's sleep, which only grows.
    func slept(at now: SuspendingClock.Instant) -> Duration {
        sleptBefore + (asleepSince.map { now - $0 } ?? .zero)
    }
}

extension VirtualMachineRunner {
    // The machine only: its report comes after, from reportHostSleep, so that the hold never waits for osmatesd.
    public func takeHostSleepHold() async -> HostSleepHold {
        guard let machine, !hasLetGo else { return .notHeld("no machine runs") }
        hostSleep.isHeld = true
        hostSleep.networkBefore = readiness.network
        guard await machine.holdForHostSleep() else {
            hostSleep.isHeld = false
            return .notHeld("the machine cannot be held now, as while it starts or restores")
        }
        return .held
    }

    // Returns once osmatesd has the report of the pause under way, whether the run loop or this call sent it, and at
    // once when nothing is paused or a stop drops paused reports.
    public func reportHostSleep() async {
        if hostSleep.isHeld, pauseReason == nil, !hasLetGo {
            await enterPause(.hostAsleep)
        }
        await pauseReported()
    }

    func pauseReported() async {
        while pauseReason != nil, !hasLetGo, !isShuttingDown,
            hostSleep.answeredPauseChanges < hostSleep.pauseChanges
        {
            await withCheckedContinuation { hostSleep.reportWaiters.append($0) }
        }
    }

    func pauseAnswered(_ change: Int) {
        hostSleep.answeredPauseChanges = max(hostSleep.answeredPauseChanges, change)
        wakePauseReportWaiters()
    }

    func wakePauseReportWaiters() {
        let waiters = hostSleep.reportWaiters
        hostSleep.reportWaiters = []
        for waiter in waiters {
            waiter.resume()
        }
    }

    // The Mac is fully awake: the hold goes, and the guest's clock is set, held or not. A held machine's release
    // resumes it, and its clock is set as after any pause; a person's pause that outlasted the sleep sets it at its own
    // resume.
    public func hostAwoke() async {
        let wasHeld = hostSleep.isHeld
        readiness.afterWake = hostSleep.networkBefore
        hostSleep.networkBefore = nil
        guard let machine else { return }
        if wasHeld {
            await releaseSleepHold(of: machine)
        }
        guard !wasHeld, !hasLetGo, !isShuttingDown, pauseReason == nil, await machine.isRunning else { return }
        clockFellBehind()
        startClockStep()
        startReadinessCheck()
    }

    func releaseSleepHold(of machine: any RunningMachine) async {
        hostSleep.isHeld = false
        await machine.releaseHostSleep()
    }

    // Only a full wake shows the Quit, so the Mac is awake; the person's pause stays.
    func liftSleepHold() async {
        await withLifecycleTurn {
            guard let machine, hostSleep.isHeld || pauseReason == .hostAsleep else { return }
            await releaseSleepHold(of: machine)
            if pauseReason == .hostAsleep {
                await leavePause()
            }
        }
    }

    // While the setting is on and the machine starts, runs or stops; a pause, a stop and a failure let go.
    func keepMacAwake() {
        guard let idleSleep, let spec = assignment?.spec else { return }
        let prevents = spec.keepsMacAwake == true && state.runsTheGuest && pauseReason == nil
        idleSleep.prevent(prevents, reason: "OSMates keeps the Mac awake while \(spec.name.prefix(64)) runs")
    }
}
