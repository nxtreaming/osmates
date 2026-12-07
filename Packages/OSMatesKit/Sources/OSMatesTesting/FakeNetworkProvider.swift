import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// A `NetworkProvider` that hands out leases without creating networks. A network runs while a lease holds it.
public final class FakeNetworkProvider: NetworkProvider {
    private struct State {
        var acquired: [NetworkSpec] = []
        var released: [NetworkLease] = []
        var leases: [UUID: NetworkSpec] = [:]
        // Run without a lease, as a spec file's machine of another osmatesd's would.
        var others: [NetworkSpec] = []
        var failure: (any Error)?
        var delay: Duration = .zero
        var holdsNext = false
        var holding: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    public init() {}

    // Makes every later `acquire` throw `error`, until `succeed()`.
    public func fail(with error: any Error) {
        state.withLock { $0.failure = error }
    }

    public func succeed() {
        state.withLock { $0.failure = nil }
    }

    // The clock its delays pass on, which tests move.
    public var clock: any Clock<Duration> {
        get { delayClock.withLock { $0 } }
        set { delayClock.withLock { $0 = newValue } }
    }

    private let delayClock = Mutex<any Clock<Duration>>(ContinuousClock())

    // Each later `acquire` takes this long, as a create of vmnet's does.
    public var delay: Duration {
        get { state.withLock { $0.delay } }
        set { state.withLock { $0.delay = newValue } }
    }

    // The next `acquire` waits until `answerHeldAcquires()`, as a create vmnet has not answered yet.
    public func holdNextAcquire() {
        state.withLock { $0.holdsNext = true }
    }

    public var heldAcquires: Int {
        state.withLock { $0.holding.count }
    }

    public func answerHeldAcquires() {
        let holding = state.withLock { state in
            defer { state.holding = [] }
            return state.holding
        }
        for continuation in holding {
            continuation.resume()
        }
    }

    public var acquired: [NetworkSpec] {
        state.withLock { $0.acquired }
    }

    public var released: [NetworkLease] {
        state.withLock { $0.released }
    }

    // The leases not yet released.
    public var held: [NetworkLease] {
        state.withLock { $0.leases.map { NetworkLease(id: $0.key, networkName: $0.value.name) } }
    }

    // A network that runs whether or not a lease holds it.
    public func run(_ spec: NetworkSpec) {
        state.withLock { $0.others.append(spec) }
    }

    public func acquire(_ spec: NetworkSpec) async throws -> NetworkLease {
        let (delay, holds) = state.withLock { state in
            defer { state.holdsNext = false }
            return (state.delay, state.holdsNext)
        }
        if holds {
            await withCheckedContinuation { continuation in state.withLock { $0.holding.append(continuation) } }
        }
        if delay > .zero {
            try await clock.sleep(for: delay)
        }
        return try state.withLock { state in
            if let failure = state.failure { throw failure }
            if let running = Self.running(in: state).first(where: { $0.name == spec.name }), running != spec {
                throw NetworkNameTaken(running: running)
            }
            state.acquired.append(spec)
            let lease = NetworkLease(networkName: spec.name)
            state.leases[lease.id] = spec
            return lease
        }
    }

    public func release(_ lease: NetworkLease) async {
        state.withLock { state in
            state.released.append(lease)
            state.leases[lease.id] = nil
        }
    }

    public func networks() async -> [NetworkSpec] {
        state.withLock { Self.running(in: $0) }
    }

    private static func running(in state: State) -> [NetworkSpec] {
        Dictionary((state.others + state.leases.values).map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            .values.sorted { $0.name < $1.name }
    }
}
