import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Recordings close a while after the delete, as osmatesd's do once the worker ends.
public final class FakeTrajectoryMachines: TrajectoryMachines, Sendable {
    private struct State {
        var source = TrajectorySource(
            name: "ubuntu", system: .linux, memorySize: 4 << 30, hostMemory: 24 << 30, inUse: 0)
        var existing: [String: VirtualMachineID] = [:]
        // Clones that started, whose agent could open a session.
        var started: Set<String> = []
        var deleted: [String] = []
        var owners: [String: Int32] = [:]
        var mostAtOnce = 0
        var cloneFailures: Set<String> = []
        var startFailures: Set<String> = []
        var deleteFailures: [String: ServiceError?] = [:]
        var checkExit: [String: Int32] = [:]
        var checks: [(machine: String, script: Data)] = []
        var startDelay = Duration.zero
        var recordings: [VirtualMachineID: [RecordingSummary]] = [:]
        // Sessions each clone's agent recorded, which close once it is deleted.
        var sessions = 1
    }

    public struct Failure: Error, CustomStringConvertible {
        public var description: String
    }

    private let state = Mutex(State())

    public init() {}

    public func setSource(_ source: TrajectorySource) {
        state.withLock { $0.source = source }
    }

    public func failClone(_ machine: String) {
        state.withLock { _ = $0.cloneFailures.insert(machine) }
    }

    public func failStart(_ machine: String) {
        state.withLock { _ = $0.startFailures.insert(machine) }
    }

    // Fails each delete of it with `error`, else with an error of no service's.
    public func failDelete(_ machine: String, with error: ServiceError? = nil) {
        state.withLock { $0.deleteFailures[machine] = .some(error) }
    }

    public func setCheckExit(_ code: Int32, for machine: String) {
        state.withLock { $0.checkExit[machine] = code }
    }

    // The clock its delays pass on, which tests move.
    public var clock: any Clock<Duration> {
        get { delayClock.withLock { $0 } }
        set { delayClock.withLock { $0 = newValue } }
    }

    private let delayClock = Mutex<any Clock<Duration>>(ContinuousClock())

    public func setStartDelay(_ delay: Duration) {
        state.withLock { $0.startDelay = delay }
    }

    public func setSessions(_ count: Int) {
        state.withLock { $0.sessions = count }
    }

    public var deleted: [String] { state.withLock { $0.deleted } }
    public var existing: [String] { state.withLock { Array($0.existing.keys).sorted() } }
    public var mostAtOnce: Int { state.withLock { $0.mostAtOnce } }
    public var owners: [String: Int32] { state.withLock { $0.owners } }
    public var checks: [(machine: String, script: Data)] { state.withLock { $0.checks } }

    public func source(named name: String) async throws -> TrajectorySource {
        try state.withLock { state in
            guard name == state.source.name else { throw ServiceError.noSuchMachine(name) }
            return state.source
        }
    }

    // A clone that fails is made all the same, as one whose answer was lost.
    public func clone(_ source: String, as name: String, owner: Int32) async throws {
        let failed = state.withLock { state in
            state.existing[name] = VirtualMachineID()
            state.owners[name] = owner
            state.mostAtOnce = max(state.mostAtOnce, state.existing.count)
            return state.cloneFailures.contains(name)
        }
        if failed { throw Failure(description: "the clone failed") }
    }

    public func start(_ machine: String) async throws {
        let (delay, fails) = state.withLock { ($0.startDelay, $0.startFailures.contains(machine)) }
        if delay > .zero {
            try await clock.sleep(for: delay)
        }
        if fails { throw ServiceError.workerNotReady(VirtualMachineID()) }
        state.withLock { _ = $0.started.insert(machine) }
    }

    public func check(_ script: Data, in machine: String, limit: Duration) async throws -> GuestProcessState {
        state.withLock { state in
            state.checks.append((machine, script))
            return GuestProcessState(isRunning: false, exitCode: state.checkExit[machine] ?? 0)
        }
    }

    public func delete(_ machine: String) async throws -> Bool {
        try state.withLock { state in
            if let failure = state.deleteFailures[machine] {
                throw failure.map { $0 as any Error } ?? Failure(description: "the delete failed")
            }
            guard let id = state.existing.removeValue(forKey: machine) else { return false }
            state.deleted.append(machine)
            let opened = Date(timeIntervalSince1970: 1_700_000_000)
            let sessions = state.started.contains(machine) ? state.sessions : 0
            state.recordings[id] = (0..<sessions).map { number in
                RecordingSummary(
                    id: RecordingID(), machine: id, name: machine, session: "\(500 + number)@1",
                    opened: opened.addingTimeInterval(Double(number)), closed: opened.addingTimeInterval(60),
                    reason: .machineDeleted, calls: 3, bytes: 100, folder: URL(filePath: "/recordings/\(machine)"))
            }
            return true
        }
    }

    public func identifier(of machine: String) async throws -> VirtualMachineID? {
        state.withLock { $0.existing[machine] }
    }

    public func recordings(of machine: VirtualMachineID) async throws -> [RecordingSummary] {
        state.withLock { $0.recordings[machine] ?? [] }
    }
}

// Agent programs that end as told, after a while, counting how many ran at once.
public final class FakeAgentPrograms: AgentPrograms, Sendable {
    private struct State {
        var runs: [(command: [String], environment: [String: String], folder: String, output: String)] = []
        var exits: [String: AgentProgramExit] = [:]
        var running = 0
        var mostAtOnce = 0
        var cancelled: [String] = []
    }

    private let state = Mutex(State())
    private let takes: Duration
    private let clock: any Clock<Duration>

    // Each program takes `takes` of `clock`.
    public init(takes: Duration = .milliseconds(20), clock: any Clock<Duration> = ContinuousClock()) {
        self.takes = takes
        self.clock = clock
    }

    public func setExit(_ exit: AgentProgramExit, for machine: String) {
        state.withLock { $0.exits[machine] = exit }
    }

    public var runs: [(command: [String], environment: [String: String], folder: String, output: String)] {
        state.withLock { $0.runs }
    }

    public var mostAtOnce: Int { state.withLock { $0.mostAtOnce } }
    public var cancelled: [String] { state.withLock { $0.cancelled } }

    public func run(
        _ command: [String], environment: [String: String], in folder: String, output: String, errors: String,
        within limit: Duration
    ) async throws -> AgentProgramExit {
        let machine = environment["OSMATES_MACHINE"] ?? ""
        state.withLock { state in
            state.runs.append((command, environment, folder, output))
            state.running += 1
            state.mostAtOnce = max(state.mostAtOnce, state.running)
        }
        defer { state.withLock { $0.running -= 1 } }
        do {
            try await clock.sleep(for: min(takes, limit))
        } catch {
            state.withLock { $0.cancelled.append(machine) }
            throw error
        }
        if limit < takes {
            return AgentProgramExit(exitCode: nil, signal: SIGTERM, timedOut: true)
        }
        return state.withLock { $0.exits[machine] } ?? AgentProgramExit(exitCode: 0)
    }
}

// Entries written as asked, each draft kept by its folder.
public final class FakeTrajectoryEntries: TrajectoryEntryWriting, Sendable {
    private let state = Mutex<[String: (recording: RecordingID, draft: TrajectoryEntryDraft)]>([:])

    public init() {}

    public var written: [String: (recording: RecordingID, draft: TrajectoryEntryDraft)] {
        state.withLock { $0 }
    }

    public func write(_ recording: RecordingID, as draft: TrajectoryEntryDraft, to folder: String) async throws
        -> TrajectoryEntry
    {
        state.withLock { $0[folder] = (recording, draft) }
        return TrajectoryEntry(id: draft.id, task: draft.task, outcome: draft.outcome, recording: recording)
    }
}
