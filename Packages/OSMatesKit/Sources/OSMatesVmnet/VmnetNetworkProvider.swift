import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization
import XPC

// `NetworkProvider` backed by vmnet. `osmatesd` uses it to own the shared and host-only networks that VMs in different
// workers join (ADR-0008, ADR-0148). A create runs through `VmnetCalls` outside the lock, and requests for one name
// while it runs share it (ADR-0078). A request takes its lease in the lock section that finds or stores the network,
// and a network goes once no lease or waiting request holds it.
public final class VmnetNetworkProvider: NetworkProvider {
    typealias Create = @Sendable (NetworkSpec) async throws -> VmnetNetwork

    private struct Creating {
        var spec: NetworkSpec
        var task: Task<VmnetNetwork, any Error>
    }

    private struct State {
        var networks: [String: (spec: NetworkSpec, network: VmnetNetwork)] = [:]
        var creating: [String: Creating] = [:]
        var book = NetworkLeaseBook()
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
        let lease = NetworkLease(networkName: spec.name)
        let task = try state.withLock { state -> Task<VmnetNetwork, any Error>? in
            if let existing = state.networks[spec.name] {
                guard existing.spec == spec else { throw NetworkNameTaken(running: existing.spec) }
                state.book.lease(lease.id, name: spec.name)
                return nil
            }
            if let creating = state.creating[spec.name] {
                guard creating.spec == spec else { throw NetworkNameTaken(running: creating.spec) }
                state.book.wait(for: spec.name)
                return creating.task
            }
            let create = create
            let task = Task { try await create(spec) }
            state.creating[spec.name] = Creating(spec: spec, task: task)
            state.book.wait(for: spec.name)
            return task
        }
        guard let task else { return lease }
        let result = await task.result
        state.withLock { state in
            if state.creating[spec.name]?.task == task {
                state.creating[spec.name] = nil
                if case .success(let network) = result {
                    state.networks[spec.name] = (spec, network)
                }
            }
            if case .success = result {
                state.book.lease(lease.id, name: spec.name)
            }
            if let name = state.book.endWait(for: spec.name) {
                state.networks[name] = nil
            }
        }
        if case .failure(let error) = result {
            throw (error as? VmnetError).map { NetworkSetupError($0.problem(at: .sharedNetwork)) } ?? error
        }
        return lease
    }

    public func release(_ lease: NetworkLease) async {
        state.withLock { state in
            if let name = state.book.release(lease.id) {
                state.networks[name] = nil
            }
        }
    }

    // How many requests wait for the create of `name` under way; 0 when none runs.
    func requests(waitingFor name: String) -> Int {
        state.withLock { $0.book.waiting(for: name) }
    }

    public func networks() async -> [NetworkSpec] {
        state.withLock { $0.networks.values.map(\.spec).sorted { $0.name < $1.name } }
    }

    // The serialised network behind `lease`, for the worker that holds it.
    public func serialization(for lease: NetworkLease) -> xpc_object_t? {
        let network = state.withLock { state in state.book.name(of: lease.id).flatMap { state.networks[$0]?.network } }
        return try? network?.serialization()
    }
}
