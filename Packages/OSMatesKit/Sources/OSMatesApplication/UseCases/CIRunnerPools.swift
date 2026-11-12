import Foundation
import OSMatesDomain

// GitHub Actions runners in throwaway clones: each pool keeps its slots filled, a slot clones the pool's source, has
// GitHub register a just-in-time runner for one job, runs GitHub's runner with it until it exits, and deletes the
// clone and the registration on every path. The registrations not yet removed outlive osmatesd in `store`, and the
// clones are run clones, which the next osmatesd deletes (ADR-0124 point 9, ADR-0184).
public actor CIRunnerPools: CIRunnerService {
    public struct Timing: Sendable {
        public var firstRetry: Duration
        public var longestRetry: Duration
        // How often a slot that the edition holds back asks again.
        public var editionCheck: Duration

        public init(
            firstRetry: Duration = .seconds(30), longestRetry: Duration = .seconds(300),
            editionCheck: Duration = .seconds(60)
        ) {
            self.firstRetry = firstRetry
            self.longestRetry = longestRetry
            self.editionCheck = editionCheck
        }
    }

    private struct Pool {
        var definition: CIRunnerPool
        var system: GuestOperatingSystem?
        var slots: [CIRunnerSlot]
        var tasks: [Task<Void, Never>] = []
        var runsEnded = 0
        var lastFailure: CIRunnerFailure?

        var status: CIRunnerPoolStatus {
            CIRunnerPoolStatus(
                pool: definition, system: system, slots: slots, runsEnded: runsEnded, lastFailure: lastFailure)
        }
    }

    // A run whose runner GitHub registered ended with a status that is not success.
    struct RunnerExited: Error, CustomStringConvertible {
        var exit: GuestProcessState

        var description: String {
            if exit.timedOut { return "GitHub's runner ran out of time" }
            if let signal = exit.signal { return "GitHub's runner ended with signal \(signal)" }
            return "GitHub's runner exited with status \(exit.exitCode.map(String.init) ?? "unknown")"
        }
    }

    private let machines: any CIRunnerMachines
    private let registry: any GitHubRunnerRegistry
    private let credentials: CredentialLibrary
    private let editions: any EditionSource
    private let store: (any CIRunnerStore)?
    private let places: CIRunnerPlaces
    private let timing: Timing
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void

    private var pools: [String: Pool] = [:]
    private var removing: Set<String> = []
    private var registrations: [CIRunnerRegistration] = []
    // The record an earlier osmatesd left, read once before anything changes it, whether a request or `start` comes
    // first.
    private var loading: Task<Void, Never>?
    // The record's pools, which fill at `start`.
    private var recorded: [String] = []

    public init(
        machines: any CIRunnerMachines, registry: any GitHubRunnerRegistry, credentials: CredentialLibrary,
        editions: any EditionSource, store: (any CIRunnerStore)? = nil, places: CIRunnerPlaces = CIRunnerPlaces(),
        timing: Timing = Timing(), now: @escaping @Sendable () -> Date = { .now },
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.machines = machines
        self.registry = registry
        self.credentials = credentials
        self.editions = editions
        self.store = store
        self.places = places
        self.timing = timing
        self.now = now
        self.log = log
    }

    // What an earlier osmatesd left: its pools fill again, and the runners it registered go from GitHub first.
    public func start() async {
        await load()
        let names = recorded
        recorded = []
        for name in names where pools[name] != nil {
            fill(name)
        }
    }

    private func load() async {
        if let loading {
            return await loading.value
        }
        let task = Task { await self.readRecord() }
        loading = task
        await task.value
    }

    private func readRecord() async {
        let record: CIRunnerRecord
        do {
            record = try store?.load() ?? CIRunnerRecord()
        } catch {
            log("The runner pools' record cannot be read, so no pool starts: \(error)")
            return
        }
        registrations = record.registrations
        await removeLeftRegistrations(of: nil)
        for definition in record.pools where pools[definition.name] == nil {
            pools[definition.name] = Pool(definition: definition, slots: emptySlots(definition.slots))
            recorded.append(definition.name)
        }
    }

    // MARK: - CIRunnerService

    public func ciRunners() -> [CIRunnerPoolStatus] {
        pools.values.map(\.status).sorted { $0.pool.name < $1.pool.name }
    }

    public func addCIRunner(_ definition: CIRunnerPool) async throws -> CIRunnerPoolStatus {
        await load()
        try await editions.require(.ciRunners, .add)
        try checked { try definition.validate() }
        let source = try await machines.source(named: definition.source)
        try checked { try definition.validate(for: source.system) }
        _ = try await authorization(for: definition)
        guard pools[definition.name] == nil, !removing.contains(definition.name) else {
            throw ServiceError.invalidInput("A runner pool named \(definition.name) exists already.")
        }
        pools[definition.name] = Pool(
            definition: definition, system: source.system, slots: emptySlots(definition.slots))
        do {
            try remember()
        } catch {
            pools[definition.name] = nil
            throw ServiceError.storageFailed("The runner pool could not be recorded: \(error)")
        }
        fill(definition.name)
        return pools[definition.name]?.status
            ?? CIRunnerPoolStatus(pool: definition, system: source.system, slots: [], runsEnded: 0, lastFailure: nil)
    }

    public func removeCIRunner(named name: String) async throws -> CIRunnerPoolStatus {
        await load()
        guard let pool = pools[name], !removing.contains(name) else {
            throw ServiceError.invalidInput("There is no runner pool named \(name).")
        }
        removing.insert(name)
        defer { removing.remove(name) }
        for task in pool.tasks {
            task.cancel()
        }
        for task in pool.tasks {
            await task.value
        }
        await removeLeftRegistrations(of: name)
        var status = pools[name]?.status ?? pool.status
        pools[name] = nil
        do {
            try remember()
        } catch {
            log("The runner pools' record could not be written after \(name) went: \(error)")
        }
        status.slots = []
        return status
    }

    // MARK: - Slots

    private func emptySlots(_ count: Int) -> [CIRunnerSlot] {
        (0..<count).map { CIRunnerSlot(index: $0, phase: .waiting, since: now()) }
    }

    private func fill(_ name: String) {
        guard let count = pools[name]?.definition.slots else { return }
        pools[name]?.tasks = (0..<count).map { index in
            Task { await self.serve(name, slot: index) }
        }
    }

    // A failed run waits before the next one, longer each time until a run succeeds.
    private func serve(_ name: String, slot index: Int) async {
        var retry = timing.firstRetry
        while !Task.isCancelled, let definition = pools[name]?.definition {
            do {
                try await editions.require(.ciRunners, .keep)
            } catch {
                set(name, index, .waiting, detail: ServiceError.text(of: error).description)
                try? await Task.sleep(for: timing.editionCheck)
                continue
            }
            do {
                try await runOnce(definition, slot: index)
                retry = timing.firstRetry
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                let text = ServiceError.text(of: error).description
                pools[name]?.lastFailure = CIRunnerFailure(at: now(), text: text)
                log("Runner pool \(name), slot \(index): \(text)")
                set(
                    name, index, .waiting,
                    detail:
                        "The last run failed, so the slot tries again in \(retry.components.seconds) seconds: \(text)")
                try? await Task.sleep(for: retry)
                retry = min(retry * 2, timing.longestRetry)
            }
        }
    }

    private func runOnce(_ definition: CIRunnerPool, slot index: Int) async throws {
        let name = definition.name
        await removeLeftRegistrations(of: name)
        let source = try await machines.source(named: definition.source)
        pools[name]?.system = source.system
        try checked { try definition.validate(for: source.system) }
        if source.system == .macOS {
            set(name, index, .waiting, detail: "Waiting for one of the \(CIRunnerPool.macOSSlots) macOS places.")
        }
        try await places.take(for: source.system)
        let clone = "\(name)-\(UUID().uuidString.prefix(8).lowercased())"
        var outcome: Result<GuestProcessState, any Error>
        do {
            let authorization = try await authorization(for: definition)
            set(name, index, .starting, clone: clone)
            let process = GuestProcessRequest(
                definition.runnerCommand(for: source.system, user: source.user),
                workingDirectory: definition.runnerFolder(for: source.system, user: source.user),
                // Windows runs a program as an account only on its desktop (ADR-0041).
                user: source.system == .windows && !definition.onDesktop ? nil : source.user,
                runsOnDesktop: definition.onDesktop)
            let exit = try await machines.run(process, from: definition.source, as: clone) {
                try await self.register(definition, system: source.system, slot: index, clone: clone, authorization)
            }
            outcome = .success(exit)
        } catch {
            outcome = .failure(error)
        }
        set(name, index, .cleaning, clone: clone, keepingRunner: true)
        // Removed whether the run was cancelled or not.
        await Task { await self.removeRegistration(ofSlot: index, in: name, clone: clone) }.value
        await places.release(for: source.system)
        pools[name]?.runsEnded += 1
        set(name, index, .waiting)
        let exit = try outcome.get()
        guard exit.exitCode == 0, exit.signal == nil, !exit.timedOut else { throw RunnerExited(exit: exit) }
    }

    // Once the clone's agent answers; the registration is recorded before the runner starts. The request is not cut
    // short by a cancel, so that a runner GitHub made is always known and removed.
    private func register(
        _ definition: CIRunnerPool, system: GuestOperatingSystem, slot index: Int, clone: String,
        _ authorization: GitHubAuthorization
    ) async throws -> [String: String] {
        set(definition.name, index, .registering, clone: clone)
        let registration = GitHubRunnerRegistration(
            api: definition.api, scope: definition.github, name: clone, labels: definition.runnerLabels(for: system),
            runnerGroup: definition.runnerGroup)
        let registry = self.registry
        let runner = try await Task { try await registry.register(registration, authorization: authorization) }.value
        registrations.append(
            CIRunnerRegistration(
                pool: definition.name, runner: runner.id, github: definition.github, api: definition.api,
                credential: definition.credential))
        do {
            try remember()
        } catch {
            log("Runner \(runner.id) of pool \(definition.name) could not be recorded: \(error)")
        }
        set(definition.name, index, .running, clone: clone, runner: runner.id)
        try Task.checkCancellation()
        return [CIRunnerPool.configurationVariable: runner.encodedConfiguration]
    }

    private func removeRegistration(ofSlot index: Int, in name: String, clone: String) async {
        guard let runner = pools[name]?.slots.first(where: { $0.index == index })?.runner,
            let registration = registrations.first(where: { $0.pool == name && $0.runner == runner })
        else { return }
        await remove(registration)
    }

    // A pool's left registrations, or every pool's with nil; one that cannot go yet stays for the next try. A runner
    // a slot holds is that slot's to remove.
    private func removeLeftRegistrations(of pool: String?) async {
        for registration in registrations where pool == nil || registration.pool == pool {
            let held = pools[registration.pool]?.slots.contains { $0.runner == registration.runner } ?? false
            if !held {
                await remove(registration)
            }
        }
    }

    private func remove(_ registration: CIRunnerRegistration) async {
        do {
            let authorization = try await authorization(
                credential: registration.credential, api: registration.api)
            try await registry.remove(
                runner: registration.runner, of: registration.github, at: registration.api,
                authorization: authorization)
        } catch {
            log("Runner \(registration.runner) of pool \(registration.pool) stays on GitHub for now: \(error)")
            return
        }
        registrations.removeAll { $0 == registration }
        do {
            try remember()
        } catch {
            log("The runner pools' record could not be written: \(error)")
        }
    }

    private func set(
        _ name: String, _ index: Int, _ phase: CIRunnerPhase, clone: String? = nil, runner: Int? = nil,
        detail: String? = nil, keepingRunner: Bool = false
    ) {
        guard let position = pools[name]?.slots.firstIndex(where: { $0.index == index }) else { return }
        let runner = keepingRunner ? pools[name]?.slots[position].runner : runner
        pools[name]?.slots[position] = CIRunnerSlot(
            index: index, phase: phase, clone: clone, runner: runner, since: now(), detail: detail)
    }

    private func remember() throws {
        try store?.save(
            CIRunnerRecord(
                pools: pools.values.map(\.definition).sorted { $0.name < $1.name }, registrations: registrations))
    }

    // MARK: - The credential

    private func authorization(for definition: CIRunnerPool) async throws -> GitHubAuthorization {
        try await authorization(credential: definition.credential, api: definition.api)
    }

    // Only to the host the credential names, in the header its use names (ADR-0160).
    private func authorization(credential name: String, api: URL) async throws -> GitHubAuthorization {
        let definition = try await credentials.definition(named: name)
        let host = CredentialHost(
            name: CredentialHost.name(of: api.host() ?? ""),
            port: api.port.flatMap { UInt16(exactly: $0) } ?? CredentialHost.defaultPort)
        guard let use = definition.use(for: host), case .header(let field, let prefix) = use.place else {
            throw ServiceError.invalidCredential(
                "Credential \"\(name)\" goes to \(host) in no header, and GitHub's API reads its token from one: give "
                    + "it a use for \(host) with the header Authorization after \"Bearer \".")
        }
        guard let value = try await credentials.value(of: definition.id) else {
            throw ServiceError.noSuchCredential(name)
        }
        return GitHubAuthorization(field: field, value: (prefix ?? "") + String(decoding: value, as: UTF8.self))
    }

    private func checked(_ body: () throws -> Void) throws {
        do {
            try body()
        } catch let error as CIRunnerError {
            throw ServiceError.invalidInput(error.description)
        }
    }
}
