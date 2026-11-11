import OSMatesApplication
import OSMatesDomain
import Synchronization

// Networks for a `JoinedNetwork`, each an object of its own as vmnet's are, and the interfaces started on them. A
// network the test refuses starts no interface, and a failing make gives no network.
public final class FakeJoinedNetworks: Sendable {
    public final class Network: Sendable {
        public let number: Int
        public let lease: NetworkLease?
        public let uplink: NetworkUplink

        init(number: Int, lease: NetworkLease?, uplink: NetworkUplink) {
            self.number = number
            self.lease = lease
            self.uplink = uplink
        }
    }

    public struct Interface: Sendable {
        public let network: Network
    }

    public struct Refused: Error, Equatable {
        public let network: Int
    }

    public struct MakeFailed: Error {}

    private struct State {
        var made: [Network] = []
        var refused: Set<Int> = []
        var failsToMake = false
        var started = 0
        var heardRefusals: [Int] = []
    }

    private let state = Mutex(State())

    public init() {}

    public var made: [Network] {
        state.withLock { $0.made }
    }

    public var started: Int {
        state.withLock { $0.started }
    }

    // The networks whose refusal the `JoinedNetwork` reported, in order.
    public var heardRefusals: [Int] {
        state.withLock { $0.heardRefusals }
    }

    public func refuseInterfaces(on network: Network) {
        _ = state.withLock { $0.refused.insert(network.number) }
    }

    public func failToMake(_ fails: Bool) {
        state.withLock { $0.failsToMake = fails }
    }

    public func joined() -> JoinedNetwork<Network> {
        JoinedNetwork(
            make: { try self.make($0, uplink: $1) },
            refused: { [self] error in
                guard let refused = error as? Refused else { return }
                state.withLock { $0.heardRefusals.append(refused.network) }
            })
    }

    public func make(_ lease: NetworkLease?, uplink: NetworkUplink = .default) throws -> Network {
        try state.withLock { state in
            guard !state.failsToMake else { throw MakeFailed() }
            let network = Network(number: state.made.count + 1, lease: lease, uplink: uplink)
            state.made.append(network)
            return network
        }
    }

    public func start(on network: Network) throws -> Interface {
        try state.withLock { state in
            guard !state.refused.contains(network.number) else { throw Refused(network: network.number) }
            state.started += 1
            return Interface(network: network)
        }
    }
}
