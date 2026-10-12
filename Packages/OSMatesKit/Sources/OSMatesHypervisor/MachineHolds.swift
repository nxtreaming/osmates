import OSMatesApplication

// Why the vCPUs are held out of the guest; its counter stands still only while a disk waits for room (ADR-0046).
struct MachineHolds {
    private var snapshots = 0
    // The images whose volumes are full, in the order they filled.
    private(set) var fullDisks: [String] = []
    private var frozenSince: UInt64?
    // Host ticks, as mach_absolute_time counts them, of the waits for room that have ended.
    private(set) var frozenTicks: UInt64 = 0

    var allowsGuest: Bool { snapshots == 0 && fullDisks.isEmpty }

    // With the wait for room under way up to `now`.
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
        if !fullDisks.isEmpty, frozenSince == nil {
            frozenSince = now
        }
    }

    // The event for the machine to report, if its state changes: the reason names the disk that filled first.
    mutating func fill(_ path: String) -> MachineEvent? {
        fullDisks.append(path)
        return fullDisks.count == 1 ? .paused(Self.fullVolume(holding: path)) : nil
    }

    mutating func free(_ path: String, at now: UInt64) -> MachineEvent? {
        guard let index = fullDisks.firstIndex(of: path) else { return nil }
        fullDisks.remove(at: index)
        guard let first = fullDisks.first else {
            frozenTicks &+= frozenSince.map { now &- $0 } ?? 0
            frozenSince = nil
            return .resumed
        }
        return index == 0 ? .paused(Self.fullVolume(holding: first)) : nil
    }

    static func fullVolume(holding path: String) -> String {
        "the volume holding \(path) is full; the machine continues once there is room"
    }
}
