import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// One machine's Snapshots window: its snapshots, newest first, with their screens, and what Take Snapshot, Revert,
// Delete, Rename, Keep and Undo Agent Session do, kept current by osmatesd's events (ADR-0079).
@MainActor
@Observable
public final class SnapshotsModel {
    public struct Timing: Sendable {
        public var eventWait: Duration
        public var jobWait: Duration
        public var retry: Duration

        public init(eventWait: Duration = .seconds(30), jobWait: Duration = .seconds(30), retry: Duration = .seconds(2))
        {
            self.eventWait = eventWait
            self.jobWait = jobWait
            self.retry = retry
        }
    }

    public enum Action: Hashable, Sendable {
        case preview, take, revert, delete, rename, keep, undo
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

    // A snapshot being taken, shown as a row until its job ends.
    public struct PendingSnapshot: Hashable, Sendable {
        public var name: String?
        public var includesMemory: Bool
        public var job: JobID?
    }

    // What the Take Snapshot sheet offers: memory, on while the machine runs, and its size.
    public struct TakeOptions: Hashable, Sendable {
        public var canIncludeMemory: Bool
        public var includesMemoryByDefault: Bool
        public var memorySize: UInt64
    }

    // What a revert's alert says (ADR-0079).
    public struct RevertPlan: Hashable, Sendable {
        public enum Afterwards: Hashable, Sendable {
            case resumes, restarts, staysStopped
        }

        public struct HardwareChange: Hashable, Sendable {
            public var from: MachineHardware
            public var to: MachineHardware
        }

        public var machine: String
        public var target: SnapshotRecord
        public var afterwards: Afterwards
        // The hardware the machine goes back to, when a memory snapshot's differs from today's.
        public var hardware: HardwareChange?
        public var savedFirst: SavedBeforeRevert
        // Revert is the default button only when something is saved first.
        public var revertIsDefault: Bool
        // Undo Agent Session, which ends the agent's session too (ADR-0077 point 10).
        public var undoes: AgentSessionMark?
    }

    public let machine: VirtualMachineID
    public private(set) var info: MachineInfo?
    // Newest first.
    public private(set) var snapshots: [SnapshotDetails] = []
    public private(set) var pending: PendingSnapshot?
    public private(set) var isLoaded = false
    // Why osmatesd does not answer, while it does not, as while it restarts; the model tries again without an alert.
    public private(set) var connectionProblem: (any Error)?
    // The machine was deleted: the model follows it no more and the window closes.
    public private(set) var isGone = false
    public var failure: Failure?
    public var selection: Set<UUID> = []

    private let service: any VirtualMachineService
    private let jobs: any JobService
    private let timing: Timing
    private var screens: [UUID: Data] = [:]
    private var screenRequests: [UUID: Task<Data?, Never>] = [:]
    private var lastSequence: UInt64?
    private var startedAt: Date?

    public init(
        machine: VirtualMachineID, service: any VirtualMachineService, jobs: any JobService,
        timing: Timing = Timing()
    ) {
        self.machine = machine
        self.service = service
        self.jobs = jobs
        self.timing = timing
    }

    public var name: String {
        info?.status.name ?? info?.configuration?.name ?? machine.description
    }

    public var state: VirtualMachineState {
        info?.status.state ?? .stopped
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
        selection = selection.filter(ids.contains)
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
                if events.contains(where: \.changesSnapshotsWindow) {
                    try await reload()
                }
            } catch {
                return
            }
        }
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

    // MARK: - Take Snapshot

    // Both engines save memory, which a running machine has and a suspended one keeps in its suspension (ADR-0064).
    public var takeOptions: TakeOptions {
        let hasMemory = state == .running || state == .paused || state == .suspended
        return TakeOptions(
            canIncludeMemory: hasMemory, includesMemoryByDefault: hasMemory,
            memorySize: info?.configuration?.memorySize ?? 0)
    }

    public func isNameInUse(_ name: String) -> Bool {
        snapshots.contains { $0.record.name == name }
    }

    // A placeholder row shows until the job ends.
    public func takeSnapshot(named name: String?, includingMemory: Bool) async {
        pending = PendingSnapshot(name: name, includesMemory: includingMemory)
        defer { pending = nil }
        do {
            let job = try await jobs.startJob(
                .snapshot(machine: machine.description, name: name, includingMemory: includingMemory))
            pending?.job = job.id
            try await finish(job)
            try await reload()
        } catch {
            failure = Failure(action: .take, error: error)
        }
    }

    // MARK: - Revert

    public func revertPlan(for target: SnapshotRecord, undoing: Bool = false) -> RevertPlan? {
        guard let info, let machine = info.configuration, let savedFirst = Self.savedFirst(by: info) else {
            return nil
        }
        let running = Self.isRunning(info.status.state)
        let afterwards: RevertPlan.Afterwards =
            target.includesMemory ? .resumes : running ? .restarts : .staysStopped
        let hardware =
            target.includesMemory && target.hardware != machine.hardware
            ? RevertPlan.HardwareChange(from: machine.hardware, to: target.hardware) : nil
        let undoes = undoing ? target.session : nil
        let revertIsDefault =
            switch savedFirst {
            case .disk, .wholeMachine: true
            case .nothing, .notAsked: false
            }
        return RevertPlan(
            machine: machine.name, target: target, afterwards: afterwards, hardware: hardware, savedFirst: savedFirst,
            revertIsDefault: revertIsDefault, undoes: undoes)
    }

    // What a revert saves first, by osmatesd's rule, also for Undo Agent Session's alerts elsewhere; nil for a machine
    // outside the library.
    public static func savedFirst(by info: MachineInfo) -> SavedBeforeRevert? {
        info.configuration?.savedBeforeRevert(state: info.status.state, pauseReason: info.status.pauseReason)
    }

    // A machine that shuts down is stopped for the revert and stays stopped.
    private static func isRunning(_ state: VirtualMachineState) -> Bool {
        state == .running || state == .paused || state == .starting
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

    // MARK: - Undo Agent Session

    // The newest snapshot of an agent's session, which Undo Agent Session returns to while it is there
    // (ADR-0077 point 10).
    public var undoTarget: SnapshotRecord? {
        snapshots.first { $0.record.session != nil }?.record
    }

    // A refusal for a newer session snapshot asks the person again, about that one (ADR-0077 point 10).
    public func undoAgentSession(confirming confirm: (RevertPlan) async -> Bool) async {
        var target = undoTarget
        while let snapshot = target, let plan = revertPlan(for: snapshot, undoing: true), await confirm(plan) {
            do {
                _ = try await service.undoAgentSession(of: machine.description, expecting: snapshot.id)
                try await reload()
                return
            } catch let error as ServiceError where error.encodedCase == .sessionSnapshotChanged {
                try? await reload()
                guard let next = undoTarget, next.id != snapshot.id else {
                    failure = Failure(action: .undo, error: error)
                    return
                }
                target = next
            } catch {
                failure = Failure(action: .undo, error: error)
                return
            }
        }
    }

    // MARK: - Delete, Rename, Keep

    public func delete(_ snapshot: SnapshotRecord) async {
        do {
            try await service.deleteSnapshot(snapshot.id.uuidString, of: machine.description)
            try await reload()
        } catch {
            failure = Failure(action: .delete, error: error)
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

    public func setKept(_ snapshot: SnapshotRecord, _ isKept: Bool) async {
        do {
            _ = try await service.editSnapshot(
                snapshot.id.uuidString, of: machine.description, SnapshotEdit(isKept: isKept))
            try await reload()
        } catch {
            failure = Failure(action: .keep, error: error)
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
    var changesSnapshotsWindow: Bool {
        switch kind {
        case .snapshotsChanged, .settingsChanged, .controlStarted, .controlEnded, .state:
            true
        default:
            false
        }
    }
}
