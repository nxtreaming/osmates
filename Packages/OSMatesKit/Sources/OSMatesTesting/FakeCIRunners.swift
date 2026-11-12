import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The pools' record in memory, as an earlier osmatesd left it.
public final class FakeCIRunnerStore: CIRunnerStore, Sendable {
    private let state: Mutex<CIRunnerRecord>

    public init(_ record: CIRunnerRecord = CIRunnerRecord()) {
        state = Mutex(record)
    }

    public var record: CIRunnerRecord {
        state.withLock { $0 }
    }

    public func load() throws -> CIRunnerRecord {
        state.withLock { $0 }
    }

    public func save(_ record: CIRunnerRecord) throws {
        state.withLock { $0 = record }
    }
}

// GitHub's runners of one test: each registration gets the next id, and a removal of one GitHub never had is fine,
// as a 404 is.
public final class FakeGitHubRunnerRegistry: GitHubRunnerRegistry, Sendable {
    public struct Removal: Hashable, Sendable {
        public var runner: Int
        public var scope: GitHubRunnerScope
        public var api: URL
        public var authorization: GitHubAuthorization
    }

    private struct State {
        var next = 100
        var registered: [(GitHubRunnerRegistration, GitHubAuthorization, Int)] = []
        var removals: [Removal] = []
        var live: Set<Int> = []
        var registrationFailure: (any Error & Sendable)?
        var removalFailure: (any Error & Sendable)?
    }

    private let state = Mutex(State())

    public init() {}

    public var registrations: [GitHubRunnerRegistration] {
        state.withLock { $0.registered.map(\.0) }
    }

    public var authorizations: [GitHubAuthorization] {
        state.withLock { $0.registered.map(\.1) }
    }

    public var removals: [Removal] {
        state.withLock { $0.removals }
    }

    // Registered and not removed.
    public var live: Set<Int> {
        state.withLock { $0.live }
    }

    public func failRegistrations(with error: (any Error & Sendable)?) {
        state.withLock { $0.registrationFailure = error }
    }

    public func failRemovals(with error: (any Error & Sendable)?) {
        state.withLock { $0.removalFailure = error }
    }

    public func register(_ registration: GitHubRunnerRegistration, authorization: GitHubAuthorization) async throws
        -> GitHubJITRunner
    {
        let id = try state.withLock { state -> Int in
            if let failure = state.registrationFailure { throw failure }
            let id = state.next
            state.next += 1
            state.registered.append((registration, authorization, id))
            state.live.insert(id)
            return id
        }
        return GitHubJITRunner(id: id, name: registration.name, encodedConfiguration: "jit-\(id)")
    }

    public func remove(runner: Int, of scope: GitHubRunnerScope, at api: URL, authorization: GitHubAuthorization)
        async throws
    {
        try state.withLock { state in
            if let failure = state.removalFailure { throw failure }
            state.removals.append(Removal(runner: runner, scope: scope, api: api, authorization: authorization))
            state.live.remove(runner)
        }
    }
}

// osmatesd's machines as a pool's slots see them: a clone is made at each run and deleted at its end, whichever way
// it ends. While `hold` is on, a run's program runs until `release` or a cancel.
public final class FakeCIRunnerMachines: CIRunnerMachines, Sendable {
    public struct Run: Hashable, Sendable {
        public var process: GuestProcessRequest
        public var source: String
        public var clone: String
    }

    private struct State {
        var sources: [String: CIRunnerSource] = [:]
        var runs: [Run] = []
        var clones: Set<String> = []
        var deleted: [String] = []
        var exit = GuestProcessState(isRunning: false, exitCode: 0)
        var failure: (any Error & Sendable)?
        var holding = false
        // Held programs by their clone.
        var waiting: [String: CheckedContinuation<Void, Never>] = [:]
        var running: [GuestOperatingSystem: Int] = [:]
        var mostAtOnce: [GuestOperatingSystem: Int] = [:]
    }

    private let state = Mutex(State())

    public init(sources: [String: CIRunnerSource] = [:]) {
        state.withLock { $0.sources = sources }
    }

    public func add(_ name: String, _ source: CIRunnerSource) {
        state.withLock { $0.sources[name] = source }
    }

    public var runs: [Run] {
        state.withLock { $0.runs }
    }

    // Clones made and not deleted yet.
    public var clones: Set<String> {
        state.withLock { $0.clones }
    }

    public var deleted: [String] {
        state.withLock { $0.deleted }
    }

    // Programs that run now, held.
    public var held: Int {
        state.withLock { $0.waiting.count }
    }

    // The most clones of a system that existed at once.
    public func mostAtOnce(_ system: GuestOperatingSystem) -> Int {
        state.withLock { $0.mostAtOnce[system] ?? 0 }
    }

    public func exit(with exit: GuestProcessState) {
        state.withLock { $0.exit = exit }
    }

    // Each run's program fails to start with it, after its environment was asked for.
    public func fail(with error: (any Error & Sendable)?) {
        state.withLock { $0.failure = error }
    }

    public func hold() {
        state.withLock { $0.holding = true }
    }

    // Every held program ends, and later ones run through.
    public func release() {
        let waiting = state.withLock { state in
            state.holding = false
            defer { state.waiting = [:] }
            return Array(state.waiting.values)
        }
        for continuation in waiting {
            continuation.resume()
        }
    }

    // The held program of one clone ends, as a runner does after its job.
    public func end(clone: String) {
        state.withLock { $0.waiting.removeValue(forKey: clone) }?.resume()
    }

    public func source(named name: String) async throws -> CIRunnerSource {
        guard let source = state.withLock({ $0.sources[name] }) else { throw ServiceError.noSuchMachine(name) }
        return source
    }

    public func run(
        _ process: GuestProcessRequest, from source: String, as clone: String,
        environment: @escaping @Sendable () async throws -> [String: String]
    ) async throws -> GuestProcessState {
        let system = try await self.source(named: source).system
        state.withLock { state in
            state.clones.insert(clone)
            state.running[system, default: 0] += 1
            state.mostAtOnce[system] = max(state.mostAtOnce[system] ?? 0, state.running[system] ?? 0)
        }
        defer {
            state.withLock { state in
                state.clones.remove(clone)
                state.deleted.append(clone)
                state.running[system, default: 1] -= 1
            }
        }
        var prepared = process
        prepared.environment.merge(try await environment()) { _, given in given }
        state.withLock { $0.runs.append(Run(process: prepared, source: source, clone: clone)) }
        if let failure = state.withLock({ $0.failure }) { throw failure }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let now = state.withLock { state -> Bool in
                    guard state.holding, !Task.isCancelled else { return true }
                    state.waiting[clone] = continuation
                    return false
                }
                if now { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.waiting.removeValue(forKey: clone) }?.resume()
        }
        try Task.checkCancellation()
        return state.withLock { $0.exit }
    }
}

// The person's machines as GitLab Runner's stages reach them: a clone, its start, the scripts it ran with their input,
// and deletes.
public final class FakeGitLabJobMachines: GitLabJobMachines, Sendable {
    public struct Clone: Hashable, Sendable {
        public var source: String
        public var name: String
        public var owner: Int32

        public init(source: String, name: String, owner: Int32) {
            self.source = source
            self.name = name
            self.owner = owner
        }
    }

    public struct Script: Hashable, Sendable {
        public var process: GuestProcessRequest
        public var input: Data
        public var machine: String
    }

    private struct State {
        var sources: [String: CIRunnerSource] = [:]
        var machines: Set<String> = []
        var clones: [Clone] = []
        var started: [String] = []
        var scripts: [Script] = []
        var deleted: [String] = []
        var exit = GuestProcessState(isRunning: false, exitCode: 0)
        var output = Data()
        var startFailure: (any Error & Sendable)?
        var runFailure: (any Error & Sendable)?
    }

    private let state = Mutex(State())

    public init(sources: [String: CIRunnerSource] = [:]) {
        state.withLock { $0.sources = sources }
    }

    public var machines: Set<String> {
        state.withLock { $0.machines }
    }

    public var clones: [Clone] {
        state.withLock { $0.clones }
    }

    public var started: [String] {
        state.withLock { $0.started }
    }

    public var scripts: [Script] {
        state.withLock { $0.scripts }
    }

    public var deleted: [String] {
        state.withLock { $0.deleted }
    }

    // A machine of that name, as one an earlier try left.
    public func leave(_ machine: String) {
        _ = state.withLock { $0.machines.insert(machine) }
    }

    public func exit(with exit: GuestProcessState, writing output: Data = Data()) {
        state.withLock {
            $0.exit = exit
            $0.output = output
        }
    }

    public func failStarts(with error: (any Error & Sendable)?) {
        state.withLock { $0.startFailure = error }
    }

    public func failRuns(with error: (any Error & Sendable)?) {
        state.withLock { $0.runFailure = error }
    }

    public func source(named name: String) async throws -> CIRunnerSource {
        guard let source = state.withLock({ $0.sources[name] }) else { throw ServiceError.noSuchMachine(name) }
        return source
    }

    public func clone(_ source: String, as name: String, owner: Int32) async throws {
        _ = try await self.source(named: source)
        try state.withLock { state in
            guard !state.machines.contains(name) else { throw ServiceError.machineExists(name) }
            state.machines.insert(name)
            state.clones.append(Clone(source: source, name: name, owner: owner))
        }
    }

    public func start(_ machine: String, progress: @escaping @Sendable (String) async -> Void) async throws {
        try state.withLock { state in
            guard state.machines.contains(machine) else { throw ServiceError.noSuchMachine(machine) }
            if let failure = state.startFailure { throw failure }
            state.started.append(machine)
        }
        await progress("Starting \(machine)")
    }

    public func run(
        _ process: GuestProcessRequest, input: Data, in machine: String,
        output: @escaping @Sendable (GuestOutputStream, Data) async throws -> Void
    ) async throws -> GuestProcessState {
        let (exit, written) = try state.withLock { state in
            guard state.machines.contains(machine) else { throw ServiceError.noSuchMachine(machine) }
            if let failure = state.runFailure { throw failure }
            state.scripts.append(Script(process: process, input: input, machine: machine))
            return (state.exit, state.output)
        }
        if !written.isEmpty {
            try await output(.standardOutput, written)
        }
        return exit
    }

    public func delete(_ machine: String) async throws -> Bool {
        state.withLock { state in
            guard state.machines.remove(machine) != nil else { return false }
            state.deleted.append(machine)
            return true
        }
    }
}
