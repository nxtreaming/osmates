import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// The Storage pane's growth (ADR-0088); the settings model hands it each MachineInfo it loads.
@MainActor
@Observable
public final class DiskGrowthModel {
    public enum Availability: Hashable, Sendable {
        case canGrow
        // Running or paused, on either engine.
        case stopFirst
        // Its saved memory holds the disk it was saved with (ADR-0064).
        case suspended
        // A job compacts or grows the disk.
        case busy(JobID)
        // The volume has less than a GiB to give it.
        case noRoom(available: UInt64)
        // A GiB more would pass the largest disk a machine has.
        case atMaximum
        // Not loaded, or not a machine of the library.
        case unavailable
    }

    public enum GuestStep: Hashable, Sendable {
        case none
        case atNextStart
        // It tries again at the next start.
        case waiting(reason: String)
        // Asking for the disk's size again starts over.
        case failed(reason: String)
    }

    public let machine: VirtualMachineID
    public private(set) var info: MachineInfo?
    public var proposedSize: UInt64 = 0
    // A refusal before the job, the service's error, or the job's failure.
    public private(set) var problem: (any Error)?
    public private(set) var job: JobID?
    public private(set) var progress: JobProgress?
    public private(set) var result: DiskGrowthResult?

    // The settings model's queue, so that a growth waits for the changes before it; false once that model is gone.
    var starts: (@MainActor (UInt64) async -> Bool)?
    private let jobs: any JobService
    private let poll: Duration
    private var following: Task<Void, Never>?
    // From a request until osmatesd started its job or refused it, while the request waits for the changes before it.
    private var isStarting = false

    public init(machine: VirtualMachineID, jobs: any JobService, poll: Duration = .seconds(1)) {
        self.machine = machine
        self.jobs = jobs
        self.poll = poll
    }

    static let gibibyte: UInt64 = 1 << 30

    public var currentSize: UInt64? {
        info?.configuration?.diskSize
    }

    // Whole GiB: from a GiB over the disk, rounded up, to what the volume can give it, at most 2 TiB.
    public var range: ClosedRange<UInt64>? {
        guard let current = currentSize else { return nil }
        let gibibyte = Self.gibibyte
        let lower = Self.smallestGrowth(of: current)
        let room = info?.disk?.volumeAvailable.map { current + $0 } ?? MachineConfiguration.maximumDiskSize
        let upper = min(MachineConfiguration.maximumDiskSize, room / gibibyte * gibibyte)
        return lower <= upper ? lower...upper : nil
    }

    public var availability: Availability {
        guard let info, let current = info.configuration?.diskSize else { return .unavailable }
        if let job = info.diskGrowth ?? info.compaction { return .busy(job) }
        if !info.status.state.isFinal { return .stopFirst }
        if info.status.state == .suspended { return .suspended }
        if Self.smallestGrowth(of: current) > MachineConfiguration.maximumDiskSize { return .atMaximum }
        guard range != nil else { return .noRoom(available: info.disk?.volumeAvailable ?? 0) }
        return .canGrow
    }

    private static func smallestGrowth(of size: UInt64) -> UInt64 {
        (size + gibibyte - 1) / gibibyte * gibibyte + gibibyte
    }

    public var guestStep: GuestStep {
        guard let growth = info?.configuration?.partitionGrowth else {
            // FreeBSD's file system grows once the person runs growfs, which its words say (ADR-0207).
            return result != nil && info?.configuration?.operatingSystem == .freeBSD ? .atNextStart : .none
        }
        guard growth.retries else { return .failed(reason: growth.problem ?? "") }
        return growth.problem.map { .waiting(reason: $0) } ?? .atNextStart
    }

    // macOS grows its system container only through the guest agent (ADR-0088).
    public var growsThroughAgent: Bool {
        info?.configuration?.operatingSystem == .macOS
    }

    // Also while a request waits to start: a second one is refused.
    public var isGrowing: Bool {
        isStarting || following != nil
    }

    public func update(_ info: MachineInfo) {
        self.info = info
        if let range, !range.contains(proposedSize) {
            proposedSize = range.lowerBound
        }
        if let job = info.diskGrowth, following == nil {
            follow(job)
        }
    }

    // Until the job ends.
    public func grow() async {
        guard !isGrowing, let current = currentSize, availability == .canGrow else { return }
        do {
            _ = try DiskGrowth.validate(current: current, requested: proposedSize)
        } catch {
            problem = error
            return
        }
        await begin(size: proposedSize)
    }

    // The guest's step starts over, at the disk's own size.
    public func askGuestAgain() async {
        guard !isGrowing, let current = currentSize, let info, info.status.state.isFinal, info.diskGrowth == nil,
            info.compaction == nil
        else { return }
        await begin(size: current)
    }

    private func begin(size: UInt64) async {
        isStarting = true
        if await starts?(size) != true {
            await start(size: size)
        }
        isStarting = false
        await following?.value
    }

    public func cancel() async {
        guard let job else { return }
        do {
            try await jobs.cancelJob(job)
        } catch {
            problem = error
        }
    }

    // Once osmatesd started the job, which the model then follows. A growth that began meanwhile, as from the command
    // line, is the one the pane follows.
    func start(size: UInt64) async {
        guard following == nil, let name = info?.configuration?.name else { return }
        problem = nil
        result = nil
        do {
            let status = try await jobs.startJob(.growDisk(machine: name, size: size))
            follow(status.id)
        } catch {
            problem = error
        }
    }

    // A growth started here or elsewhere, as by `osmates vm set --disk`, until it ends.
    private func follow(_ id: JobID) {
        job = id
        progress = nil
        following = Task { [weak self, jobs, poll] in
            var status: JobStatus?
            while !Task.isCancelled {
                guard let current = try? await jobs.job(id, waiting: poll) else { break }
                status = current
                guard self?.job == id else { return }
                self?.progress = current.progress
                if current.state.isFinal { break }
            }
            self?.finish(status, of: id)
        }
    }

    // Only the job the pane follows ends what it shows.
    private func finish(_ status: JobStatus?, of id: JobID) {
        guard job == id else { return }
        following = nil
        job = nil
        progress = nil
        switch status?.state {
        case .succeeded:
            if case .diskGrowth(let growth) = status?.result {
                result = growth
            }
        case .failed:
            problem = status?.failure
        case .cancelled, .running, nil:
            break
        }
    }
}
