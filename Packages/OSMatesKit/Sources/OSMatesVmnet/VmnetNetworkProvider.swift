import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization
import XPC

/// `NetworkProvider` backed by vmnet. `osmatesd` uses it to own the shared networks that VMs in different
/// workers join (ADR-0008).
public final class VmnetNetworkProvider: NetworkProvider {
    private struct State {
        var networks: [String: (spec: NetworkSpec, network: VmnetNetwork)] = [:]
        var leases: [UUID: String] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    public func acquire(_ spec: NetworkSpec) async throws -> NetworkLease {
        try spec.validate()
        return try state.withLock { state in
            if let existing = state.networks[spec.name] {
                guard existing.spec == spec else { throw VmnetNetworkProviderError.conflictingSpecification(spec.name) }
            } else {
                state.networks[spec.name] = (spec, try VmnetNetwork(spec: spec))
            }
            let lease = NetworkLease(networkName: spec.name)
            state.leases[lease.id] = spec.name
            return lease
        }
    }

    public func networkNames() async -> [String] {
        state.withLock { $0.networks.keys.sorted() }
    }

    /// The serialised network behind `lease`, for the worker that holds it.
    public func serialization(for lease: NetworkLease) -> xpc_object_t? {
        let network = state.withLock { state in state.leases[lease.id].flatMap { state.networks[$0]?.network } }
        return try? network?.serialization()
    }
}

public enum VmnetNetworkProviderError: Error, Equatable, Sendable, CustomStringConvertible {
    /// A network with this name exists and was created from a different spec.
    case conflictingSpecification(String)

    public var description: String {
        switch self {
        case .conflictingSpecification(let name):
            "A network named \"\(name)\" already exists with a different configuration."
        }
    }
}
