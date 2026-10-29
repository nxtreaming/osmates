import OSMatesApplication
import OSMatesDomain

// What holds a Virtualization.framework machine paused: the room on its volume (ADR-0073), the person (ADR-0048),
// snapshots (ADR-0053) and the Mac's sleep (ADR-0109). The volume's hold outranks the person's, which outranks the
// Mac's sleep, in what the machine reports; a snapshot is no reason. A stop lifts the volume's hold and the person's for
// the guest's shutdown, until a time or until the volume runs out. The time leaves out a sleep of the Mac, as the
// shutdown's grace does, and a hold for the Mac's sleep during the lift moves its end out by the time held, so that
// dark wakes do not run it down.
struct FrameworkHolds: Equatable {
    private(set) var room: PauseReason?
    private(set) var isPausedByPerson = false
    private var snapshots = 0
    private(set) var liftedUntil: SuspendingClock.Instant?
    private(set) var sleepHeldSince: SuspendingClock.Instant?
    private var reported: PauseReason?

    var isLiftedForShutdown: Bool { liftedUntil != nil }

    var isHeldForSleep: Bool { sleepHeldSince != nil }

    var reason: PauseReason? {
        guard !isLiftedForShutdown else { return isHeldForSleep ? .hostAsleep : nil }
        return room ?? (isPausedByPerson ? .person : isHeldForSleep ? .hostAsleep : nil)
    }

    var wantsPaused: Bool { snapshots > 0 || reason != nil }

    mutating func setRoom(_ hold: PauseReason?) {
        room = hold
        // Nothing is left to lift once the volume has its room.
        if hold == nil {
            liftedUntil = nil
        }
    }

    // A pause during a lift ends the lift, so that the machine pauses and the volume's hold comes back.
    mutating func holdForPerson() {
        isPausedByPerson = true
        liftedUntil = nil
    }

    mutating func releasePerson() {
        isPausedByPerson = false
    }

    mutating func beginSnapshot() {
        snapshots += 1
    }

    mutating func endSnapshot() {
        snapshots = max(0, snapshots - 1)
    }

    // The person's pause ends with it: the guest is asked to shut down.
    mutating func liftForShutdown(until end: SuspendingClock.Instant) {
        liftedUntil = end
        isPausedByPerson = false
    }

    // The volume nearly ran out during the shutdown.
    mutating func endLift() {
        liftedUntil = nil
    }

    // Once only: the first hold's start counts.
    mutating func holdForSleep(at now: SuspendingClock.Instant) {
        if sleepHeldSince == nil {
            sleepHeldSince = now
        }
    }

    // The lift's new end, which needs a timer of its own, when a lift goes on.
    @discardableResult
    mutating func releaseSleep(at now: SuspendingClock.Instant) -> SuspendingClock.Instant? {
        guard let since = sleepHeldSince else { return nil }
        sleepHeldSince = nil
        liftedUntil = liftedUntil.map { $0 + (now - since) }
        return liftedUntil
    }

    // True when a lift ended because its time passed by `now`; never while the Mac's sleep holds the machine.
    mutating func expireLift(at now: SuspendingClock.Instant) -> Bool {
        guard !isHeldForSleep, let end = liftedUntil, now >= end else { return false }
        liftedUntil = nil
        return true
    }

    // The event for the machine to report when its reason changed since the last report, in the order the holds
    // changed.
    mutating func report() -> MachineEvent? {
        guard reason != reported else { return nil }
        reported = reason
        return reason.map(MachineEvent.paused) ?? .resumed
    }
}
