import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization
import XPC

// `NetworkProvider` backed by vmnet. `osmatesd` uses it to own the shared networks that VMs in different workers join
// (ADR-0008). A create runs through `VmnetCalls` outside the lock, and requests for one name while it runs share it
// (ADR-0078).
public final class VmnetNetworkProvider: NetworkProvider {
    typealias Create = @Sendable (NetworkSpec) async throws -> VmnetNetwork

    private struct Creating {
        var spec: NetworkSpec
        var task: Task<VmnetNetwork, any Error>
        // The requests that wait for it, its first included.
        var requests = 1
    }

    private struct State {
        var networks: [String: (spec: NetworkSpec, network: VmnetNetwork)] = [:]
        var creating: [String: Creating] = [:]
        var leases: [UUID: String] = [:]
    }

    private let state = Mutex(State())
    private let create: Create

    public convenience init() {
        self.init { spec in try await VmnetCalls.process.network(spec) }
    }

    init(create: @escaping Create) {
        self.create = create
    }

    public func acquire(_ spec: NetworkSpec) async throws -> NetworkLease {
        try spec.validate()
        let task = try state.withLock { state -> Task<VmnetNetwork, any Error>? in
            if let existing = state.networks[spec.name] {
                guard existing.spec == spec else { throw VmnetNetworkProviderError.conflictingSpecification(spec.name) }
                return nil
            }
            if let creating = state.creating[spec.name] {
                guard creating.spec == spec else { throw VmnetNetworkProviderError.conflictingSpecification(spec.name) }
                state.creating[spec.name]?.requests += 1
                return creating.task
            }
            let create = create
            let task = Task { try await create(spec) }
            state.creating[spec.name] = Creating(spec: spec, task: task)
            return task
        }
        if let task {
            let result = await task.result
            try state.withLock { state in
                if state.creating[spec.name]?.task == task {
                    state.creating[spec.name] = nil
                    if case .success(let network) = result {
                        state.networks[spec.name] = (spec, network)
                    }
                }
                if case .failure(let error) = result {
                    throw (error as? VmnetError).map { NetworkSetupError($0.problem(at: .sharedNetwork)) } ?? error
                }
            }
        }
        return state.withLock { state in
            let lease = NetworkLease(networkName: spec.name)
            state.leases[lease.id] = spec.name
            return lease
        }
    }

    // How many requests wait for the create of `name` under way; 0 when none runs.
    func requests(waitingFor name: String) -> Int {
        state.withLock { $0.creating[name]?.requests ?? 0 }
    }

    public func networks() async -> [NetworkSpec] {
        state.withLock { $0.networks.values.map(\.spec).sorted { $0.name < $1.name } }
    }

    // The serialised network behind `lease`, for the worker that holds it.
    public func serialization(for lease: NetworkLease) -> xpc_object_t? {
        let network = state.withLock { state in state.leases[lease.id].flatMap { state.networks[$0]?.network } }
        return try? network?.serialization()
    }
}

public enum VmnetNetworkProviderError: Error, Equatable, Sendable, CustomStringConvertible {
    // A network with this name exists and was created from a different spec.
    case conflictingSpecification(String)

    public var description: String {
        switch self {
        case .conflictingSpecification(let name):
            "A network named \"\(name)\" already exists with a different configuration."
        }
    }
}
