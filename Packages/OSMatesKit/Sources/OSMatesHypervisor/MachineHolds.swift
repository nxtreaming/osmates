import OSMatesApplication
import OSMatesDomain

// Why the vCPUs are held out of the guest. Its counter stands still while a disk waits for room (ADR-0046) and while
// the person pauses it (ADR-0048), not for a snapshot. A full volume is the reason reported before the person's pause.
struct MachineHolds {
    private var snapshots = 0
    // The images whose volumes are full, in the order they filled.
    private(set) var fullDisks: [String] = []
    private(set) var isPausedByPerson = false
    private var frozenSince: UInt64?
    // Host ticks, as mach_absolute_time counts them, of the frozen holds that have ended.
    private(set) var frozenTicks: UInt64 = 0

    var allowsGuest: Bool { snapshots == 0 && !freezes }

    private var freezes: Bool { !fullDisks.isEmpty || isPausedByPerson }

    var reason: PauseReason? {
        if let disk = fullDisks.first { return .volumeFull(path: disk) }
        return isPausedByPerson ? .person : nil
    }

    // With the frozen hold under way up to `now`.
    func frozenTicks(at now: UInt64) -> UInt64 {
        frozenTicks &+ (frozenSince.map { now &- $0 } ?? 0)
    }

    mutating func holdForSnapshot() {
        snapshots += 1
    }

    mutating func releaseSnapshot() {
        snapshots = max(0, snapshots - 1)
    }

    // No vCPU runs the guest from `now`, so its counter can stop there without going back.
    mutating func guestStopped(at now: UInt64) {
        if freezes, frozenSince == nil {
            frozenSince = now
        }
    }

    // The event for the machine to report, if its reason changes.
    mutating func fill(_ path: String) -> MachineEvent? {
        let before = reason
        fullDisks.append(path)
        return change(from: before, at: nil)
    }

    mutating func free(_ path: String, at now: UInt64) -> MachineEvent? {
        guard let index = fullDisks.firstIndex(of: path) else { return nil }
        let before = reason
        fullDisks.remove(at: index)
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

    private mutating func change(from before: PauseReason?, at now: UInt64?) -> MachineEvent? {
        if !freezes, let now {
            frozenTicks &+= frozenSince.map { now &- $0 } ?? 0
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
