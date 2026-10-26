import Darwin
import Foundation
import OSMatesDomain
import Synchronization

// Reads the free space of each volume that holds one of a machine's writable files, on a queue of its own, and says
// when the machine has to hold for room and when it may go on (ADR-0073). One read at a time: a stuck statfs delays
// only the next.
final class VolumeMonitor: @unchecked Sendable {
    enum Report: Equatable, Sendable {
        // The volume's hold, which names the first writable file on the volume that ran low first, and that volume's
        // free space; nil once every volume has its room again.
        case hold(PauseReason?, free: UInt64?)
        // A hold lifted for the guest's shutdown has to come back.
        case runningOut
    }

    // A volume by its file system ID, and its free space in bytes; nil when the file cannot be read.
    typealias Reading = @Sendable (URL) -> (volume: UInt64, available: UInt64)?

    private struct Volume {
        var id: UInt64
        var path: String
        var watch: VolumeWatch
    }

    private struct Shared {
        var isStopped = false
        // Whether the volumes have the room to lift the hold for a shutdown, as last read.
        var allowsLift = true
    }

    private let queue = DispatchQueue(label: "com.osmates.virtualization.volumes", qos: .userInitiated)
    private let files: [URL]
    private let read: Reading
    private let base: @Sendable () -> UInt64
    private let now: @Sendable () -> ContinuousClock.Instant
    private let report: @Sendable (Report) -> Void
    private let interval: Duration
    private let liftedInterval: Duration
    private let shared = Mutex(Shared())
    // The rest is the queue's.
    private var volumes: [Volume] = []
    // Volumes that went low, oldest first.
    private var low: [UInt64] = []
    private var held: PauseReason?
    private var isLifted = false
    private var ranOut = false
    private var currentBase: UInt64?
    private var baseReadAt: ContinuousClock.Instant?
    private var timer: DispatchSourceTimer?
    private var readingInterval: Duration?

    // `files` in order of the names a hold gives: writable disks first. `base` is read once a second.
    init(
        files: [URL], read: @escaping Reading = VolumeMonitor.freeSpace, base: @escaping @Sendable () -> UInt64,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        interval: Duration = HostRoom.readings, liftedInterval: Duration = HostRoom.liftedReadings,
        report: @escaping @Sendable (Report) -> Void
    ) {
        self.files = files
        self.read = read
        self.base = base
        self.now = now
        self.interval = interval
        self.liftedInterval = liftedInterval
        self.report = report
    }

    func start() {
        queue.async { [self] in schedule() }
    }

    // No report comes after it returns.
    func stop() {
        shared.withLock { $0.isStopped = true }
        queue.async { [self] in
            timer?.cancel()
            timer = nil
        }
    }

    // Read every 50 ms while lifted, so that the last of the room is not overrun.
    func setLifted(_ lifted: Bool) {
        queue.async { [self] in
            isLifted = lifted
            ranOut = false
            if timer != nil {
                schedule()
            }
        }
    }

    var allowsLift: Bool {
        shared.withLock { $0.allowsLift }
    }

    private func schedule() {
        guard !shared.withLock({ $0.isStopped }) else { return }
        let every = isLifted ? liftedInterval : interval
        guard readingInterval != every || timer == nil else { return }
        readingInterval = every
        timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let nanoseconds = Int(every / .nanoseconds(1))
        timer.schedule(
            deadline: .now(), repeating: .nanoseconds(nanoseconds), leeway: .nanoseconds(nanoseconds / 10))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    // On the queue.
    private func tick() {
        let time = now()
        var changed = false
        if baseReadAt.map({ time - $0 >= .seconds(1) }) ?? true {
            baseReadAt = time
            let base = base()
            if base != currentBase {
                currentBase = base
                for index in volumes.indices {
                    changed = note(volumes[index].watch.setBase(base, at: time), of: volumes[index].id) || changed
                }
            }
        }
        var seen: Set<UInt64> = []
        for file in files {
            guard let reading = read(file), seen.insert(reading.volume).inserted else { continue }
            let index =
                volumes.firstIndex { $0.id == reading.volume }
                ?? {
                    volumes.append(
                        Volume(
                            id: reading.volume, path: file.path,
                            watch: VolumeWatch(base: currentBase ?? HostRoom.reserve)))
                    return volumes.count - 1
                }()
            changed = note(volumes[index].watch.observe(reading.available, at: time), of: reading.volume) || changed
        }
        let lift = volumes.allSatisfy { volume in
            guard let available = volume.watch.available else { return true }
            return !VolumeWatch.holdsAgainWhileLifted(
                available, fallInLastSecond: volume.watch.fall(within: .seconds(1), at: time))
        }
        var reports: [Report] = []
        if changed {
            let volume = low.first.flatMap { id in volumes.first { $0.id == id } }
            let hold = volume.map { PauseReason.volumeLow(path: $0.path, resumesAt: $0.watch.resumesAt) }
            if hold != held {
                held = hold
                reports.append(.hold(hold, free: volume?.watch.available))
            }
        }
        if isLifted, !lift, !ranOut {
            ranOut = true
            reports.append(.runningOut)
        }
        // Under the lock, so that none comes once `stop` returns.
        shared.withLock { shared in
            shared.allowsLift = lift
            guard !shared.isStopped else { return }
            for report in reports {
                self.report(report)
            }
        }
    }

    // For tests: one reading now, and the interval the timer reads at.
    func readOnce() {
        queue.sync { tick() }
    }

    var currentInterval: Duration? {
        queue.sync { readingInterval }
    }

    // True when the volume's change may change the hold.
    private func note(_ change: VolumeWatch.Change?, of volume: UInt64) -> Bool {
        switch change {
        case .low:
            if !low.contains(volume) { low.append(volume) }
            return true
        case .roomy:
            low.removeAll { $0 == volume }
            return true
        case nil:
            return false
        }
    }

    // statfs(2)'s f_bavail: free blocks, without what macOS may purge, on the volume of f_fsid.
    static let freeSpace: Reading = { file in
        var status = statfs()
        guard statfs(file.path, &status) == 0 else { return nil }
        let volume =
            UInt64(UInt32(bitPattern: status.f_fsid.val.0)) << 32 | UInt64(UInt32(bitPattern: status.f_fsid.val.1))
        return (volume, status.f_bavail * UInt64(status.f_bsize))
    }
}
