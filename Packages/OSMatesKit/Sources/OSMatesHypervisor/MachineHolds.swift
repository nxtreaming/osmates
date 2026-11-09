import OSMatesApplication
import OSMatesDomain

// The guest's counter stands still for every hold: a store's stall (ADR-0046, ADR-0051), the person's pause (ADR-0048),
// a snapshot's copy (ADR-0053), which also holds a save of the machine's memory (ADR-0064), and the Mac's sleep
// (ADR-0109). A store's reason outranks the person's pause, which outranks the Mac's sleep; a snapshot is no reason to
// report.
struct MachineHolds {
    private var snapshots = 0
    private(set) var stalls: [(key: String, reason: PauseReason)] = []
    private(set) var isPausedByPerson = false
    private(set) var isHeldForSleep = false
    private var frozenSince: UInt64?
    // Host ticks, as mach_absolute_time counts them, of the frozen holds that have ended.
    private(set) var frozenTicks: UInt64 = 0
    // When the last frozen hold ended, in host ticks.
    private(set) var lastHoldEnd: UInt64?
    // What a restored machine's counter trails the host's by before any hold, kept apart from the time it stood still.
    private var counterBase: UInt64 = 0

    var allowsGuest: Bool { !freezes }

    private var freezes: Bool { snapshots > 0 || !stalls.isEmpty || isPausedByPerson || isHeldForSleep }

    var reason: PauseReason? {
        stalls.first?.reason ?? (isPausedByPerson ? .person : isHeldForSleep ? .hostAsleep : nil)
    }

    // With the frozen hold under way up to `now`.
    func frozenTicks(at now: UInt64) -> UInt64 {
        frozenTicks &+ (frozenSince.map { now &- $0 } ?? 0)
    }

    // The guest's counter at `now`, in host ticks: the same value all through a frozen hold.
    func guestTicks(at now: UInt64) -> UInt64 {
        now &- counterBase &- frozenTicks(at: now)
    }

    // The vtimer offset of every vCPU that enters the guest.
    var counterOffset: UInt64 {
        counterBase &+ frozenTicks
    }

    // A restored machine's counter goes on from the saved one, as if it had stood still since the save (ADR-0064).
    // Before any vCPU runs.
    mutating func continueCounter(from saved: UInt64, at now: UInt64) {
        counterBase = GuestCounter.offset(continuing: saved, at: now)
        frozenTicks = 0
        frozenSince = nil
        guestStopped(at: now)
    }

    mutating func holdForSnapshot() {
        snapshots += 1
    }

    mutating func releaseSnapshot(at now: UInt64) {
        let before = reason
        snapshots = max(0, snapshots - 1)
        _ = change(from: before, at: now)
    }

    // No vCPU runs the guest from `now`, so its counter can stop there without going back.
    mutating func guestStopped(at now: UInt64) {
        if freezes, frozenSince == nil {
            frozenSince = now
        }
    }

    // The event for the machine to report, if its reason changes.
    mutating func stall(_ key: String, reason: PauseReason) -> MachineEvent? {
        let before = self.reason
        if let index = stalls.firstIndex(where: { $0.key == key }) {
            stalls[index].reason = reason
        } else {
            stalls.append((key, reason))
        }
        return change(from: before, at: nil)
    }

    mutating func free(_ key: String, at now: UInt64) -> MachineEvent? {
        guard let index = stalls.firstIndex(where: { $0.key == key }) else { return nil }
        let before = reason
        stalls.remove(at: index)
        return change(from: before, at: now)
    }

    mutating func holdForPerson() -> MachineEvent? {
        let before = reason
        isPausedByPerson = true
        return change(from: before, at: nil)
    }

    mutating func releasePerson(at now: UInt64) -> MachineEvent? {
        let before = reason
        isPausedByPerson = false
        return change(from: before, at: now)
    }

    mutating func holdForSleep() -> MachineEvent? {
        let before = reason
        isHeldForSleep = true
        return change(from: before, at: nil)
    }

    mutating func releaseSleep(at now: UInt64) -> MachineEvent? {
        let before = reason
        isHeldForSleep = false
        return change(from: before, at: now)
    }

    private mutating func change(from before: PauseReason?, at now: UInt64?) -> MachineEvent? {
        if !freezes, let now {
            if let frozenSince {
                frozenTicks &+= now &- frozenSince
                lastHoldEnd = now
            }
            frozenSince = nil
        }
        let after = reason
        guard after != before else { return nil }
        return after.map(MachineEvent.paused) ?? .resumed
    }

    static func fullVolume(holding path: String) -> String {
        PauseReason.volumeFull(path: path).cause
    }
}
