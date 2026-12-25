import Foundation
import OSMatesMobileDomain

// The Macs this device is paired with, each kept connected.
public actor MacLibrary {
    public enum Contents: Hashable, Sendable {
        case loading
        // The list is there and can't be read, so nothing is written over it.
        case unreadable
        case macs([MacSnapshot])
    }

    public enum Removal: Sendable { case fromBoth, fromThisDevice }

    // The newest only: a reader that is late misses nothing it still needs.
    public nonisolated let updates: AsyncStream<Contents>
    private let update: AsyncStream<Contents>.Continuation

    private let store: any MacStore
    private let connector: any MacConnecting
    private let paths: any NetworkPaths
    private let clock: any Clock<Duration>
    private let now: @Sendable () -> Date

    private var contents = Contents.loading
    private var keepers: [String: MacKeeper] = [:]
    private var watch: Task<Void, Never>?
    private var lastPath: NetworkPath?
    private var isPaused = false

    public init(
        store: any MacStore, connector: any MacConnecting, paths: any NetworkPaths,
        clock: any Clock<Duration> = ContinuousClock(), now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.store = store
        self.connector = connector
        self.paths = paths
        self.clock = clock
        self.now = now
        (updates, update) = AsyncStream.makeStream(of: Contents.self, bufferingPolicy: .bufferingNewest(1))
    }

    public func start() async {
        let macs: [PairedMac]
        do {
            macs = try await store.load()
        } catch {
            return show(.unreadable)
        }
        show(.macs(macs.map { MacSnapshot(mac: $0) }))
        for mac in macs { await keep(mac) }
        guard watch == nil else { return }
        let changes = paths.changes()
        watch = Task { [weak self] in
            for await path in changes { await self?.pathChanged(path) }
        }
    }

    public func stop() async {
        watch?.cancel()
        watch = nil
        for keeper in keepers.values { await keeper.stop() }
        keepers = [:]
        update.finish()
    }

    // MARK: - The app's life

    public func enterBackground() async {
        isPaused = true
        for keeper in keepers.values { await keeper.pause() }
    }

    // Also once a system alert is gone, which may have been the one for the local network.
    public func enterForeground() async {
        isPaused = false
        if contents == .unreadable { return await start() }
        for keeper in keepers.values where await !keeper.snapshot.state.isConnected { await keeper.connect() }
    }

    private func pathChanged(_ path: NetworkPath) async {
        defer { lastPath = path }
        guard let lastPath, lastPath != path, !isPaused else { return }
        for keeper in keepers.values { await keeper.connect() }
    }

    // MARK: - Macs

    public var macs: [PairedMac] { snapshots.map(\.mac) }

    // Also before the library started, as when a notification's button starts the app in the background.
    func known() async -> [PairedMac] {
        guard contents == .loading else { return macs }
        return (try? await store.load()) ?? []
    }

    // Nil while the list isn't read, or can't be.
    var macIDs: Set<String>? { if case .macs(let macs) = contents { Set(macs.map(\.id)) } else { nil } }

    // Those whose questions and machines are what the Mac has now.
    var current: [MacSnapshot] { snapshots.filter(\.isCurrent) }

    // Nil for a Mac out of reach.
    public func connected(_ id: String) -> MacSnapshot? { snapshots.first { $0.id == id && $0.state.isConnected } }

    // Another program changed the list.
    public func reload() async {
        guard contents != .loading, contents != .unreadable, let kept = try? await store.load() else { return }
        for gone in snapshots.map(\.mac) where !kept.contains(where: { $0.id == gone.id }) {
            await keepers.removeValue(forKey: gone.id)?.stop()
        }
        let changed = kept.filter { mac in snapshots.first { $0.id == mac.id }?.mac.pin != mac.pin }
        let shown = snapshots
        show(
            .macs(
                kept.map { mac in
                    shown.first { $0.id == mac.id && $0.mac.pin == mac.pin } ?? MacSnapshot(mac: mac)
                }))
        for mac in changed {
            await keepers.removeValue(forKey: mac.id)?.stop()
            await keep(mac)
        }
    }

    // Nil for a Mac that isn't connected.
    func current(_ id: String) -> MacSnapshot? { current.first { $0.id == id } }

    // A Mac that is paired again takes its old place.
    public func add(_ mac: PairedMac) async throws {
        guard contents != .unreadable else { throw CocoaError(.fileReadCorruptFile) }
        var macs = macs
        if let index = macs.firstIndex(where: { $0.id == mac.id }) { macs[index] = mac } else { macs.append(mac) }
        try await store.save(macs)
        var snapshots = snapshots
        if let index = snapshots.firstIndex(where: { $0.id == mac.id }) {
            snapshots[index] = MacSnapshot(mac: mac)
        } else {
            snapshots.append(MacSnapshot(mac: mac))
        }
        show(.macs(snapshots))
        await keepers.removeValue(forKey: mac.id)?.stop()
        await keep(mac)
    }

    // The whole list as an iPhone gives it to its Apple Watch. A connection that works stays.
    public func replace(with macs: [PairedMac]) async {
        guard contents != .loading, contents != .unreadable else { return }
        let old = snapshots
        let new = macs.map { mac -> MacSnapshot in
            guard let known = old.first(where: { $0.id == mac.id }), known.mac.isSamePairing(as: mac),
                known.isCurrent || known.mac.addresses == mac.addresses
            else { return MacSnapshot(mac: mac) }
            return known
        }
        guard new != old else { return }
        try? await store.save(new.map(\.mac))
        show(.macs(new))
        let ended = old.filter { !new.contains($0) }.compactMap { keepers.removeValue(forKey: $0.id) }
        for keeper in ended { await keeper.stop() }
        for snapshot in new where keepers[snapshot.id] == nil { await keep(snapshot.mac) }
    }

    // The Mac is told where it can be reached. Out of reach, it keeps this device until a person removes it there.
    public func remove(_ id: String) async throws -> Removal {
        let isGoneThere: Bool
        do throws(MacFailure) {
            try await read(id) { link throws(MacFailure) in try await link.removeThisDevice() }
            isGoneThere = true
        } catch {
            isGoneThere = error == .removed
        }
        try await store.save(macs.filter { $0.id != id })
        let keeper = keepers.removeValue(forKey: id)
        show(.macs(snapshots.filter { $0.id != id }))
        await keeper?.stop()
        return isGoneThere ? .fromBoth : .fromThisDevice
    }

    public func retry(_ id: String) async {
        await keepers[id]?.connect()
    }

    public func read<Value: Sendable>(
        _ id: String, _ body: @Sendable (any MacLink) async throws(MacFailure) -> Value
    ) async throws(MacFailure) -> Value {
        guard let keeper = keepers[id] else {
            throw await known().contains { $0.id == id } ? MacFailure.unreachable : MacFailure.removed
        }
        return try await keeper.read(body)
    }

    // What goes through the machine's agent. A machine that only just started has it soon, and the Mac says until when
    // it waits for one.
    public func readGuest<Value: Sendable>(
        _ machine: MachineReference, _ body: @Sendable (any MacLink) async throws(MacFailure) -> Value
    ) async throws(MacFailure) -> Value {
        while true {
            do throws(MacFailure) { return try await read(machine.macID, body) } catch {
                guard error.isRefusal(MacProblem.guestUnavailable), await isStartingUp(machine),
                    (try? await clock.sleep(for: Self.guestDelay)) != nil
                else { throw error }
            }
        }
    }

    static let guestDelay = Duration.seconds(2)

    private func isStartingUp(_ machine: MachineReference) async -> Bool {
        let details = try? await read(machine.macID) { link throws(MacFailure) in
            try await link.machine(machine.machineID)
        }
        return details?.guestAgent == .starting
    }

    public func link(to id: String) async throws(MacFailure) -> any MacLink {
        guard let keeper = keepers[id] else { throw .unreachable }
        return try await keeper.currentLink()
    }

    // Over the connection there is, or one of its own that ends with the call: in the background none is kept.
    func visit<Value: Sendable>(
        _ id: String, within limit: Duration,
        _ body: @escaping @Sendable (any MacLink) async throws(MacFailure) -> Value
    ) async throws(MacFailure) -> Value {
        let link = await keepers[id]?.openLink
        guard let mac = await known().first(where: { $0.id == id }) else { throw .removed }
        let answer: Result<Value, MacFailure>? = await within(limit, on: clock) { [connector] in
            do throws(MacFailure) {
                let used: any MacLink
                if let link { used = link } else { used = try await connector.connect(to: mac).link }
                defer { if link == nil { used.close() } }
                return .success(try await body(used))
            } catch {
                return .failure(error)
            }
        }
        guard let answer else { throw .unreachable }
        return try answer.get()
    }

    // `reason` stands beside Touch ID or the passcode when the Mac asks for a proof.
    public func confirming<Value: Sendable>(
        _ reason: String, on id: String, _ body: @Sendable (any MacLink) async throws(MacFailure) -> Value
    ) async throws(MacFailure) -> Value {
        do {
            return try await Confirming.$reason.withValue(reason) { try await read(id, body) }
        } catch {
            throw error as? MacFailure ?? .unreachable
        }
    }

    public func carryOut(
        _ order: MacOrder, on id: String, key: OrderKey, reason: String = ""
    ) async throws(MacFailure) -> OrderAnswer {
        guard let keeper = keepers[id] else { throw .unreachable }
        do {
            return try await Confirming.$reason.withValue(reason) { try await keeper.carryOut(order, key: key) }
        } catch {
            throw error as? MacFailure ?? .unreachable
        }
    }

    // The question as the Mac has it after an answer over another connection too.
    func took(_ question: AgentQuestion) async { await keepers[question.macID]?.took(question) }

    // MARK: -

    private var snapshots: [MacSnapshot] {
        if case .macs(let snapshots) = contents { snapshots } else { [] }
    }

    private func keep(_ mac: PairedMac) async {
        let keeper = MacKeeper(mac: mac, connector: connector, clock: clock, now: now) { [weak self] snapshot in
            await self?.take(snapshot)
        }
        keepers[mac.id] = keeper
        if isPaused { await keeper.pause() } else { await keeper.connect() }
    }

    private func take(_ snapshot: MacSnapshot) async {
        var snapshots = snapshots
        guard keepers[snapshot.id] != nil, let index = snapshots.firstIndex(where: { $0.id == snapshot.id }) else {
            return
        }
        let isNew = snapshots[index].mac != snapshot.mac
        snapshots[index] = snapshot
        show(.macs(snapshots))
        // A list that can't be written now is written after the next connect.
        if isNew { try? await store.save(snapshots.map(\.mac)) }
    }

    private func show(_ contents: Contents) {
        self.contents = contents
        update.yield(contents)
    }
}

extension PairedMac {
    fileprivate func isSamePairing(as other: PairedMac) -> Bool {
        (id, deviceID, pin) == (other.id, other.deviceID, other.pin)
            && (signingKey, sealingKey) == (other.signingKey, other.sealingKey)
    }
}
