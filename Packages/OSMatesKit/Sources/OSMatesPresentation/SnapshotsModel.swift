import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// The order the person sorts a machine's snapshots in by a column's header.
public struct SnapshotSort: Hashable, Sendable {
    public enum Key: String, Hashable, Sendable, CaseIterable {
        case name, created, contents, origin, size, kept
    }

    public var key: Key
    public var ascending: Bool

    public init(_ key: Key, ascending: Bool) {
        self.key = key
        self.ascending = ascending
    }

    public static let newestFirst = SnapshotSort(.created, ascending: false)
}

// One machine's snapshots in the library, kept current by osmatesd's events (ADR-0079, ADR-0155 point 10).
@MainActor
@Observable
public final class SnapshotsModel {
    public struct Timing: Sendable {
        public var eventWait: Duration
        public var jobWait: Duration
        public var retry: Duration
        // Windows' shutdown before Shut Down and Compact, which waits out its servicing (ADR-0060).
        public var shutdownWait: Duration

        public init(
            eventWait: Duration = .seconds(30), jobWait: Duration = .seconds(30), retry: Duration = .seconds(2),
            shutdownWait: Duration = .seconds(600)
        ) {
            self.eventWait = eventWait
            self.jobWait = jobWait
            self.retry = retry
            self.shutdownWait = shutdownWait
        }
    }

    public enum Action: Hashable, Sendable {
        case preview, take, revert, delete, rename, keep, compact
    }

    public struct Failure: Identifiable, Sendable {
        public let id = UUID()
        public var action: Action
        public var error: any Error

        public init(action: Action, error: any Error) {
            self.action = action
            self.error = error
        }
    }

    // A snapshot being taken, shown as the first row until its job ends.
    public struct PendingSnapshot: Hashable, Sendable {
        public var name: String?
        public var includesMemory: Bool
        public var job: JobID?
    }

    // What a revert's alert says (ADR-0079).
    public struct RevertPlan: Hashable, Sendable {
        public enum Afterwards: Hashable, Sendable {
            case resumes, restarts, staysStopped
        }

        public struct HardwareChange: Hashable, Sendable {
            public var from: MachineHardware
            public var to: MachineHardware

            public init(from: MachineHardware, to: MachineHardware) {
                self.from = from
                self.to = to
            }
        }

        public var machine: String
        public var target: SnapshotRecord
        public var afterwards: Afterwards
        // The hardware the machine goes back to, when a memory snapshot's differs from today's.
        public var hardware: HardwareChange?
        public var savedFirst: SavedBeforeRevert
        // Revert is the default button only when something is saved first.
        public var revertIsDefault: Bool

        public init(
            machine: String, target: SnapshotRecord, afterwards: Afterwards, hardware: HardwareChange?,
            savedFirst: SavedBeforeRevert, revertIsDefault: Bool
        ) {
            self.machine = machine
            self.target = target
            self.afterwards = afterwards
            self.hardware = hardware
            self.savedFirst = savedFirst
            self.revertIsDefault = revertIsDefault
        }
    }

    public let machine: VirtualMachineID
    public private(set) var info: MachineInfo?
    // Newest first, as osmatesd lists them.
    public private(set) var snapshots: [SnapshotDetails] = []
    // The snapshots in the person's order.
    public private(set) var rows: [SnapshotDetails] = []
    public private(set) var pending: PendingSnapshot? {
        didSet { changed() }
    }
    // Moves on whenever the rows or what they say change, which the table reloads by.
    public private(set) var generation = 0
    public private(set) var isLoaded = false
    // Why osmatesd does not answer, while it does not, as while it restarts; the model tries again without an alert.
    public private(set) var connectionProblem: (any Error)?
    // The machine was deleted: the model follows it no more.
    public private(set) var isGone = false
    public var failure: Failure?
    // One snapshot: every action takes the one the person chose.
    public var selection: UUID?
    public var sort = SnapshotSort.newestFirst {
        didSet {
            if sort != oldValue { changed() }
        }
    }

    private let service: any VirtualMachineService
    private let jobs: any JobService
    private let files: any HostFileSystem
    private let quickLookFolder: URL
    private let timing: Timing
    private var screens: [UUID: Data] = [:]
    private var screenRequests: [UUID: Task<Data?, Never>] = [:]
    private var quickLookCopies: Set<String> = []
    private var quickLookRequest: UUID?
    private var lastSequence: UInt64?
    private var startedAt: Date?

    // `quickLookFolder` is the app's temporary folder for Quick Look's copies, which it empties at launch.
    public init(
        machine: VirtualMachineID, service: any VirtualMachineService, jobs: any JobService,
        files: any HostFileSystem, quickLookFolder: URL, timing: Timing = Timing()
    ) {
        self.machine = machine
        self.service = service
        self.jobs = jobs
        self.files = files
        self.quickLookFolder = quickLookFolder
        self.timing = timing
    }

    public var name: String {
        info?.status.name ?? info?.configuration?.name ?? machine.description
    }

    public var state: VirtualMachineState {
        info?.status.state ?? .stopped
    }

    // The machine as the engine knows it, so Take Snapshot follows the rule of every other surface (ADR-0155 point 6).
    public var condition: MachineCondition {
        Self.condition(of: info, isSnapshotPending: pending != nil)
    }

    public var canTakeSnapshot: Bool {
        isLoaded && MachineActions(condition).allows(.takeSnapshot)
    }

    public var memorySize: UInt64? {
        info?.configuration?.memorySize
    }

    public var selected: SnapshotDetails? {
        selection.flatMap(details(of:))
    }

    // Loads, then follows the machine's events until cancelled or the machine is deleted.
    public func run() async {
        while !Task.isCancelled, !isGone {
            if await load() {
                await follow()
            } else if !isGone {
                try? await Task.sleep(for: timing.retry)
            }
        }
    }

    @discardableResult
    public func load() async -> Bool {
        do {
            startedAt = try await service.status().startedAt
            lastSequence = try await service.events(after: nil, of: machine.description, waiting: .zero).last?.sequence
            try await reload()
            isLoaded = true
            connectionProblem = nil
            return true
        } catch ServiceError.noSuchMachine {
            isGone = true
            return false
        } catch {
            connectionProblem = error
            return false
        }
    }

    private func reload() async throws {
        info = try await service.info(of: machine.description)
        // Manifests keep whole seconds; within one, the later listed was taken later.
        snapshots = try await service.snapshots(of: machine.description, includingReclaimableBytes: true)
            .enumerated()
            .sorted { ($0.element.record.createdAt, $0.offset) > ($1.element.record.createdAt, $1.offset) }
            .map(\.element)
        let ids = Set(snapshots.map(\.id))
        screens = screens.filter { ids.contains($0.key) }
        if let selection, !ids.contains(selection) {
            self.selection = nil
        }
        changed()
    }

    private func follow() async {
        while !Task.isCancelled {
            do {
                let events = try await service.events(
                    after: lastSequence ?? 0, of: machine.description, waiting: timing.eventWait)
                // A daemon that restarted numbers its events from 1 again.
                guard try await service.status().startedAt == startedAt else { return }
                lastSequence = events.last?.sequence ?? lastSequence
                if events.contains(where: { $0.kind == .deleted }) {
                    isGone = true
                    return
                }
                if events.contains(where: \.changesSnapshotsView) {
                    try await reload()
                }
            } catch {
                return
            }
        }
    }

    private func changed() {
        rows = Self.sorted(snapshots, by: sort)
        generation += 1
    }

    // Equal keys keep osmatesd's order, newest first, or oldest first for an ascending sort by date.
    static func sorted(_ snapshots: [SnapshotDetails], by sort: SnapshotSort) -> [SnapshotDetails] {
        guard sort.key != .created else { return sort.ascending ? snapshots.reversed() : snapshots }
        return snapshots.enumerated().sorted { first, second in
            let order = compare(first.element, second.element, by: sort.key)
            guard order != .orderedSame else { return first.offset < second.offset }
            return order == (sort.ascending ? .orderedAscending : .orderedDescending)
        }
        .map(\.element)
    }

    private static func compare(_ first: SnapshotDetails, _ second: SnapshotDetails, by key: SnapshotSort.Key)
        -> ComparisonResult
    {
        switch key {
        case .name: first.record.name.localizedStandardCompare(second.record.name)
        case .created: compare(first.record.createdAt, second.record.createdAt)
        case .contents: compare(contentsRank(first.record), contentsRank(second.record))
        case .origin: compare(originRank(first.record.origin), originRank(second.record.origin))
        case .size: compare(first.space?.allocated ?? 0, second.space?.allocated ?? 0)
        case .kept: compare(first.record.isKept ? 1 : 0, second.record.isKept ? 1 : 0)
        }
    }

    private static func compare<Value: Comparable>(_ first: Value, _ second: Value) -> ComparisonResult {
        first < second ? .orderedAscending : first > second ? .orderedDescending : .orderedSame
    }

    // Most first: memory and disk, the disk, then a disk as after a power cut.
    private static func contentsRank(_ record: SnapshotRecord) -> Int {
        record.includesMemory ? 0 : record.isCrashConsistent ? 2 : 1
    }

    // The person's first, then what OSMates, agents and programs in the machine took.
    private static func originRank(_ origin: SnapshotOrigin) -> Int {
        switch origin {
        case .manual: 0
        case .beforeRevert: 1
        case .agentSession: 2
        case .agent: 3
        case .schedule(.hourly): 4
        case .schedule(.daily): 5
        case .schedule(.never): 6
        case .beforeUpdate: 7
        case .beforeDrivers: 8
        case .guest: 9
        case .beforeGuestRevert: 10
        case .codeSession: 11
        case .beforeMacOSUpdate: 12
        case .beforeFirmwareUpdate: 13
        }
    }

    private static func condition(of info: MachineInfo?, isSnapshotPending: Bool) -> MachineCondition {
        guard let info else { return MachineCondition(phase: .stopped, origin: nil) }
        let origin: MachineCondition.Origin =
            switch info.configuration {
            case nil: .specFile
            case let configuration? where configuration.isEphemeral: .temporary
            case let configuration? where configuration.isTemplate: .template
            case _?: .library
            }
        return MachineCondition(
            phase: MachineCondition.Phase(info.status.state), pauseReason: info.status.pauseReason, origin: origin,
            isListed: true, engine: info.configuration?.engine, system: info.configuration?.operatingSystem,
            hasDisplay: info.configuration?.display != nil, hasWorker: info.status.workerProcessIdentifier != nil,
            agent: info.status.control.map { MachineCondition.Agent(name: $0.name, isPaused: $0.isPaused) },
            isSnapshotPending: isSnapshotPending)
    }

    // MARK: - Screens

    // Each snapshot's screen is asked for once.
    public func screen(of snapshot: UUID) async -> Data? {
        if let png = screens[snapshot] { return png }
        guard snapshots.first(where: { $0.id == snapshot })?.hasScreen == true else { return nil }
        if let request = screenRequests[snapshot] { return await request.value }
        let (service, machine) = (service, machine)
        let request = Task { try? await service.snapshotScreen(snapshot.uuidString, of: machine.description) }
        screenRequests[snapshot] = request
        let png = await request.value
        screenRequests[snapshot] = nil
        if let png {
            screens[snapshot] = png
        }
        return png
    }

    // MARK: - Quick Look

    // An overtaken request removes its own copy.
    public func quickLookCopy(of snapshot: UUID) async -> URL? {
        let request = UUID()
        quickLookRequest = request
        guard let details = details(of: snapshot), let png = await screen(of: snapshot), quickLookRequest == request
        else { return nil }
        let name = details.record.name.map { "/:".contains($0) ? "-" : $0 }
        let folder = quickLookFolder.appending(path: request.uuidString).path(percentEncoded: false)
        let copy = URL(filePath: folder, directoryHint: .isDirectory).appending(path: "\(String(name)).png")
        do {
            let sink = try files.createFile(copy.path(percentEncoded: false))
            do {
                try await sink.write(png)
                _ = try await sink.finish()
            } catch {
                await sink.cancel()
                throw error
            }
        } catch {
            try? files.remove(folder)
            if quickLookRequest == request {
                failure = Failure(action: .preview, error: error)
            }
            return nil
        }
        guard quickLookRequest == request else {
            try? files.remove(folder)
            return nil
        }
        quickLookCopies.insert(folder)
        return copy
    }

    public func closeQuickLook() {
        quickLookRequest = nil
        for folder in quickLookCopies {
            try? files.remove(folder)
        }
        quickLookCopies = []
    }

    // MARK: - Take Snapshot

    public func isNameInUse(_ name: String, besides snapshot: UUID? = nil) -> Bool {
        snapshots.contains { $0.record.name == name && $0.id != snapshot }
    }

    // A placeholder row shows until the job ends.
    public func takeSnapshot(named name: String?, includingMemory: Bool, force: Bool = false) async {
        pending = PendingSnapshot(name: name, includesMemory: includingMemory)
        defer { pending = nil }
        do {
            let job = try await jobs.startJob(
                .snapshot(machine: machine.description, name: name, includingMemory: includingMemory, force: force))
            pending?.job = job.id
            try await finish(job)
            try await reload()
        } catch {
            failure = Failure(action: .take, error: error)
        }
    }

    // MARK: - Revert

    public func revertPlan(for target: SnapshotRecord) -> RevertPlan? {
        guard let info, let machine = info.configuration, let savedFirst = Self.savedFirst(by: info) else {
            return nil
        }
        let afterwards = afterwards(reverting: target)
        let hardware =
            target.includesMemory && target.hardware != machine.hardware
            ? RevertPlan.HardwareChange(from: machine.hardware, to: target.hardware) : nil
        let revertIsDefault =
            switch savedFirst {
            case .disk, .wholeMachine: true
            case .nothing, .notAsked: false
            }
        return RevertPlan(
            machine: machine.name, target: target, afterwards: afterwards, hardware: hardware, savedFirst: savedFirst,
            revertIsDefault: revertIsDefault)
    }

    // What a revert saves first, by osmatesd's rule, also for Undo Agent Session's alerts elsewhere; nil for a machine
    // outside the library.
    public static func savedFirst(by info: MachineInfo) -> SavedBeforeRevert? {
        info.configuration?.savedBeforeRevert(state: info.status.state, pauseReason: info.status.pauseReason)
    }

    // What the machine does once reverted, as osmatesd's revert decides it, which the inspector says too.
    public func afterwards(reverting target: SnapshotRecord) -> RevertPlan.Afterwards {
        target.includesMemory ? .resumes : Self.isRunning(state) ? .restarts : .staysStopped
    }

    // A machine that shuts down is stopped for the revert and stays stopped.
    private static func isRunning(_ state: VirtualMachineState) -> Bool {
        state == .running || state == .paused || state == .starting
    }

    // A template's snapshots are listed, renamed, kept and deleted, never reverted to (ADR-0161 point 3).
    public var canRevert: Bool {
        isLoaded && pending == nil && condition.origin != .template
    }

    public func revert(to target: SnapshotRecord) async {
        do {
            let job = try await jobs.startJob(.revert(machine: machine.description, snapshot: target.id.uuidString))
            try await finish(job)
            try await reload()
        } catch {
            failure = Failure(action: .revert, error: error)
        }
    }

    // MARK: - Delete, Rename, Keep

    public func delete(_ snapshot: SnapshotRecord) async {
        await delete(snapshot.id.uuidString, force: false)
    }

    private func delete(_ snapshot: String, force: Bool) async {
        do {
            try await service.deleteSnapshot(snapshot, of: machine.description, force: force)
            try await reload()
        } catch {
            failure = Failure(action: .delete, error: error)
        }
    }

    // MARK: - A disk that may stall Windows (ADR-0053)

    // What the window does of a failure's actions: the step again, forced, and Shut Down and Compact.
    public static let failureActions: Set<RecoveryAction.Kind> = [.compactDisk, .goAheadWhileRunning]

    public func actions(of failure: Failure) -> [RecoveryAction] {
        Explanation(failure.error).actions.filter { Self.failureActions.contains($0.kind) }
    }

    public func perform(_ action: RecoveryAction) async {
        switch action {
        case .goAheadWhileRunning(_, .snapshot(let name, let memory)):
            await takeSnapshot(named: name, includingMemory: memory, force: true)
        case .goAheadWhileRunning(_, .deleteSnapshot(let snapshot)):
            await delete(snapshot, force: true)
        case .compactDisk:
            await shutDownAndCompact()
        default:
            break
        }
    }

    // Windows shuts down as Shut Down has it; the compaction is then a job the library follows.
    private func shutDownAndCompact() async {
        do {
            try await service.stop(machine)
            let deadline = ContinuousClock.now + timing.shutdownWait
            while try await service.info(of: machine.description).status.state != .stopped {
                guard ContinuousClock.now < deadline else { throw ServiceError.compactingRunningMachine(name) }
                try await Task.sleep(for: timing.retry)
            }
            _ = try await jobs.startJob(.compactDisk(machine: machine.description))
            try await reload()
        } catch {
            failure = Failure(action: .compact, error: error)
        }
    }

    // A name another snapshot has is refused.
    @discardableResult
    public func rename(_ snapshot: SnapshotRecord, to name: String) async -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard trimmed != snapshot.name else { return true }
        do {
            _ = try await service.editSnapshot(
                snapshot.id.uuidString, of: machine.description, SnapshotEdit(name: trimmed))
            try await reload()
            return true
        } catch {
            failure = Failure(action: .rename, error: error)
            return false
        }
    }

    // A refused change puts the row's checkbox back.
    public func setKept(_ snapshot: SnapshotRecord, _ isKept: Bool) async {
        do {
            _ = try await service.editSnapshot(
                snapshot.id.uuidString, of: machine.description, SnapshotEdit(isKept: isKept))
            try await reload()
        } catch {
            failure = Failure(action: .keep, error: error)
            changed()
        }
    }

    public func details(of snapshot: UUID) -> SnapshotDetails? {
        snapshots.first { $0.id == snapshot }
    }

    // MARK: - Jobs

    private func finish(_ started: JobStatus) async throws {
        var status = started
        while !status.state.isFinal {
            status = try await jobs.job(started.id, waiting: timing.jobWait)
        }
        if let failure = status.failure {
            throw failure
        }
        if status.state == .cancelled {
            throw CancellationError()
        }
    }
}

extension VirtualMachineEvent {
    // What changes the list, the machine's state, or an agent's lease, whose end ends its session snapshot.
    var changesSnapshotsView: Bool {
        switch kind {
        case .snapshotsChanged, .settingsChanged, .controlStarted, .controlEnded, .state:
            true
        default:
            false
        }
    }
}
