import Foundation

// The room a Virtualization.framework machine keeps on its volume, and what starts, clones and snapshots need first
// (ADR-0073). The framework does not tell the host when a guest's write fails, so the machine pauses before one can.
public enum HostRoom {
    public static let readings = Duration.milliseconds(250)
    // While a hold is lifted for the guest's shutdown, so that the last of the room is not overrun.
    public static let liftedReadings = Duration.milliseconds(50)
    // The guest's shutdown, and what a guest writing 2 GB/s puts in the host's cache between two readings.
    public static let writesBetweenReadings: UInt64 = 2 << 30
    // Overwrites of blocks a snapshot, a clone or the cloud image shares, which f_bavail shows up to about 300 ms late:
    // 2 GB/s over the lag `IntegrationTests.VolumeRoom` measures, with room to spare.
    public static let sharedOverwrites: UInt64 = 2 << 30
    public static let reserve = writesBetweenReadings + sharedOverwrites
    // Above the reserve, so that a machine that resumes does not pause again at once.
    public static let margin: UInt64 = 2 << 30
    // What a start, a clone or a snapshot of a library machine needs free: the mark a paused machine continues at.
    public static let toRun = reserve + margin
    // While a hold is lifted for the guest's shutdown, the volume may fall this far before the hold comes back.
    public static let lastResort: UInt64 = 512 << 20
    // A volume that falls fast moves the reserve up by twice what it lost in this window.
    public static let window = Duration.seconds(2)
    // How long a volume keeps its room before a paused machine continues.
    public static let settle = Duration.seconds(3)
    // The pause's own quantity with a flat lead: shared blocks make any estimate of what machines can still write too
    // low (ADR-0110).
    public static let warning = reserve + (10 << 30)
    public static let warningCleared = warning + margin
    public static let roomCheck = Duration.seconds(15)
}

// A snapshot programs in the guest or an agent ask for needs the library's volume to keep ADR-0073's floor beside what
// the machine's root disk takes now and, with memory, its memory file: a new snapshot can come to hold at most the
// blocks its disk holds now (ADR-0131, ADR-0079).
public struct SnapshotRoom: Hashable, Sendable {
    public enum Asker: Hashable, Sendable {
        case programs
        case agent
    }

    public var free: UInt64
    public var floor: UInt64
    public var allocated: UInt64
    public var memory: UInt64?

    public init(free: UInt64, floor: UInt64 = HostRoom.toRun, allocated: UInt64, memory: UInt64? = nil) {
        self.free = free
        self.floor = floor
        self.allocated = allocated
        self.memory = memory
    }

    public var needed: UInt64 {
        floor + allocated + (memory ?? 0)
    }

    // Nil when there is room.
    public func refusal(of machine: String, by asker: Asker) -> String? {
        guard free < needed else { return nil }
        let memory = self.memory.map { " and its memory (\(DiskGrowth.spoken($0)))" } ?? ""
        let snapshot =
            switch asker {
            case .programs: "A snapshot that programs in \(machine) ask for"
            case .agent: "A snapshot of \(machine) that an agent asks for"
            }
        return "The Mac has \(DiskGrowth.spoken(free)) free. \(snapshot) needs room for \(machine)'s disk as it is now "
            + "(\(DiskGrowth.spoken(allocated)))\(memory) beside the \(DiskGrowth.spoken(floor)) that starts need, so "
            + "OSMates did not take it."
    }
}

// One volume's free space, read again and again: whether a machine on it should pause, and when it can go on.
public struct VolumeWatch: Sendable {
    public enum Change: Equatable, Sendable {
        case low
        case roomy
    }

    // The reserve when nothing writes fast; a test may set its own (ADR-0073).
    public private(set) var base: UInt64
    public private(set) var isLow = false
    private var samples: [(at: ContinuousClock.Instant, available: UInt64)] = []
    private var roomySince: ContinuousClock.Instant?

    public init(base: UInt64 = HostRoom.reserve) {
        self.base = base
    }

    // The free space a paused machine continues at once nothing writes fast, which its reason names.
    public var resumesAt: UInt64 { base + HostRoom.margin }

    public var available: UInt64? { samples.last?.available }

    // The base, or twice what the volume lost in the window, if that is more.
    public func reserve(at now: ContinuousClock.Instant) -> UInt64 {
        guard let available else { return base }
        let highest = samples.filter { now - $0.at <= HostRoom.window }.map(\.available).max() ?? available
        let fall = highest > available ? highest - available : 0
        return max(base, fall.multipliedReportingOverflow(by: 2).overflow ? .max : fall * 2)
    }

    // What the volume lost in the last `span`, for a hold lifted for the guest's shutdown.
    public func fall(within span: Duration, at now: ContinuousClock.Instant) -> UInt64 {
        guard let available else { return 0 }
        let highest = samples.filter { now - $0.at <= span }.map(\.available).max() ?? available
        return highest > available ? highest - available : 0
    }

    public mutating func observe(_ available: UInt64, at now: ContinuousClock.Instant) -> Change? {
        samples.removeAll { now - $0.at > HostRoom.window }
        samples.append((now, available))
        return judge(at: now)
    }

    // A new base takes effect at once, with the last reading; a paused machine's mark moves with it.
    public mutating func setBase(_ base: UInt64, at now: ContinuousClock.Instant) -> Change? {
        guard base != self.base else { return nil }
        self.base = base
        let wasLow = isLow
        let change = judge(at: now)
        if change == nil, wasLow, isLow {
            return .low
        }
        return change
    }

    private mutating func judge(at now: ContinuousClock.Instant) -> Change? {
        guard let available else { return nil }
        let reserve = reserve(at: now)
        guard isLow else {
            guard available < reserve else { return nil }
            isLow = true
            roomySince = nil
            return .low
        }
        // A reading under the mark starts the wait over, with the reserve as it is at each reading.
        guard available >= reserve + HostRoom.margin else {
            roomySince = nil
            return nil
        }
        let since = roomySince ?? now
        roomySince = since
        guard now - since >= HostRoom.settle else { return nil }
        isLow = false
        roomySince = nil
        return .roomy
    }

    // While a hold is lifted for the guest's shutdown.
    public static func holdsAgainWhileLifted(_ available: UInt64, fallInLastSecond fall: UInt64) -> Bool {
        available < max(HostRoom.lastResort, fall.multipliedReportingOverflow(by: 2).overflow ? .max : fall * 2)
    }
}
