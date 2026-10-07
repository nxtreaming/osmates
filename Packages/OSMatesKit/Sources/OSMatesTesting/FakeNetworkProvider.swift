import OSMatesApplication
import OSMatesDomain
import Synchronization

/// A `NetworkProvider` that hands out leases without creating networks.
public final class FakeNetworkProvider: NetworkProvider {
    private let state = Mutex<(acquired: [NetworkSpec], failure: (any Error)?)>(([], nil))

    public init() {}

    /// Makes every later `acquire` throw `error`.
    public func fail(with error: any Error) {
        state.withLock { $0.failure = error }
    }

    public var acquired: [NetworkSpec] {
        state.withLock { $0.acquired }
    }

    public func acquire(_ spec: NetworkSpec) async throws -> NetworkLease {
        try state.withLock { state in
            if let failure = state.failure { throw failure }
            state.acquired.append(spec)
        }
        return NetworkLease(networkName: spec.name)
    }

    public func networkNames() async -> [String] {
        Set(acquired.map(\.name)).sorted()
    }
}
