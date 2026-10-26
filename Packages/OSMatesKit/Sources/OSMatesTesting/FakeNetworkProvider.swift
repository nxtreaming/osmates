import OSMatesApplication
import OSMatesDomain
import Synchronization

// A `NetworkProvider` that hands out leases without creating networks.
public final class FakeNetworkProvider: NetworkProvider {
    private struct State {
        var acquired: [NetworkSpec] = []
        var failure: (any Error)?
        var delay: Duration = .zero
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

    // Each later `acquire` takes this long, as a create of vmnet's does.
    public var delay: Duration {
        get { state.withLock { $0.delay } }
        set { state.withLock { $0.delay = newValue } }
    }

    public var acquired: [NetworkSpec] {
        state.withLock { $0.acquired }
    }

    public func acquire(_ spec: NetworkSpec) async throws -> NetworkLease {
        let delay = state.withLock { $0.delay }
        if delay > .zero {
            try await Task.sleep(for: delay)
        }
        try state.withLock { state in
            if let failure = state.failure { throw failure }
            state.acquired.append(spec)
        }
        return NetworkLease(networkName: spec.name)
    }

    public func networks() async -> [NetworkSpec] {
        Dictionary(acquired.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first }).values
            .sorted { $0.name < $1.name }
    }
}
