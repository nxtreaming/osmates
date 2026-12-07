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
    private let uplink: @Sendable () -> NetworkUplink
    private let create: Create
    private let admissions = NetworkAdmissions()

    public convenience init(uplink: @escaping @Sendable () -> NetworkUplink = { .default }) {
        self.init(uplink: uplink) { spec in try await VmnetCalls.process.network(spec) }
    }

    init(uplink: @escaping @Sendable () -> NetworkUplink = { .default }, create: @escaping Create) {
        self.uplink = uplink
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
            // A shared network that names no external interface sends through the tunnel of the Mac's internet
            // route as it is made, at vmnet's MTU of 1500; its spec stays the one asked, which every lease of the name
            // compares with (ADR-0078 point 12, amended).
            let (create, uplink) = (create, uplink)
            let task = Task { try await create(spec.following(uplink())) }
            state.creating[spec.name] = Creating(spec: spec, task: task)
            state.book.wait(for: spec.name)
            return task
        }
        guard let task else { return try await admitted(lease) }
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
                admissions.forget(name)
            }
        }
        if case .failure(let error) = result {
            throw (error as? VmnetError).map { NetworkSetupError($0.problem(at: .sharedNetwork)) } ?? error
        }
        return try await admitted(lease)
    }

    public func release(_ lease: NetworkLease) async {
        state.withLock { state in
            if let name = state.book.release(lease.id) {
                state.networks[name] = nil
                admissions.forget(name)
            }
        }
    }

    private func admitted(_ lease: NetworkLease) async throws -> NetworkLease {
        do {
            try await admissions.admitted(lease.networkName)
        } catch {
            await release(lease)
            throw error
        }
        return lease
    }

    // How many requests wait for the create of `name` under way; 0 when none runs.
    func requests(waitingFor name: String) -> Int {
        state.withLock { $0.book.waiting(for: name) }
    }

    public func networks() async -> [NetworkSpec] {
        state.withLock { $0.networks.values.map(\.spec).sorted { $0.name < $1.name } }
    }

    // Runs after a network is made and before any machine gets a lease of it; each request waits for it, and one that
    // fails fails the requests that waited and runs again for the next.
    public func whenCreated(_ body: @escaping @Sendable () async throws -> Void) {
        admissions.admit(with: body)
    }

    // Each network's subnet and IPv6 prefix, which This Network's listener closes out (ADR-0151 point 2).
    public func ranges() -> [IPRange] {
        state.withLock { state in
            state.networks.values.flatMap { entry in
                [IPRange(address: .ipv4(entry.network.subnet.address), prefixLength: entry.network.subnet.prefixLength)]
                    .compactMap(\.self) + [entry.network.ipv6Prefix].compactMap(\.self)
            }
        }
    }

    // The serialised network behind `lease`, for the worker that holds it.
    public func serialization(for lease: NetworkLease) -> xpc_object_t? {
        let network = state.withLock { state in state.book.name(of: lease.id).flatMap { state.networks[$0]?.network } }
        return try? network?.serialization()
    }
}

// Each network's leases wait until This Network's listener has closed it out (ADR-0151 point 2): every request for it,
// not only the one that made it, and a request after a failure tries again. A network made again under its name is
// closed out again.
final class NetworkAdmissions: Sendable {
    private enum Phase {
        case admitting(Task<Void, any Error>)
        case admitted
    }

    private let phases = Mutex<[String: Phase]>([:])
    // In a struct: a Debug build re-wraps a closure that is a Mutex's whole value at each withLock.
    private let body = Mutex(Body())

    private struct Body {
        var run: (@Sendable () async throws -> Void)?
    }

    func admit(with body: @escaping @Sendable () async throws -> Void) {
        self.body.withLock { $0.run = body }
    }

    func forget(_ name: String) {
        phases.withLock { phases in
            if case .admitted? = phases[name] { phases[name] = nil }
        }
    }

    func admitted(_ name: String) async throws {
        let body = body.withLock { $0.run }
        let task = phases.withLock { phases -> Task<Void, any Error>? in
            switch phases[name] {
            case .admitted?: return nil
            case .admitting(let task)?: return task
            case nil:
                let task = Task<Void, any Error> {
                    if let body { try await body() }
                }
                phases[name] = .admitting(task)
                return task
            }
        }
        guard let task else { return }
        let result = await task.result
        try phases.withLock { phases in
            if case .admitting(let running)? = phases[name], running == task {
                if case .success = result {
                    phases[name] = .admitted
                } else {
                    phases[name] = nil
                }
            }
            try result.get()
        }
    }
}
