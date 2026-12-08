import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization
import XPC

// `NetworkProvider` backed by vmnet. `osmatesd` uses it to own the shared and host-only networks that VMs in different
// workers join (ADR-0008, ADR-0148). A create runs through `VmnetCalls` outside the lock, and requests for one name
// while it runs share it (ADR-0078). A request takes its lease in the lock section that finds or stores the network,
// and a network goes once no lease or waiting request holds it. A shared network that names no interface is made for
// the Mac's uplink and made again for a new one, on its subnet, once its machines left it (ADR-0078, amended
// 2026-12-08).
public final class VmnetNetworkProvider: NetworkProvider {
    typealias Create = @Sendable (NetworkSpec) async throws -> VmnetNetwork
    typealias Subnet = @Sendable (VmnetNetwork) -> IPv4Subnet

    // How long a remake waits for vmnet's release of the old network before it asks for its subnet anyway.
    static let releaseWait = Duration.seconds(2)

    private struct Creating {
        var spec: NetworkSpec
        var uplink: NetworkUplink
        var task: Task<VmnetNetwork, any Error>
    }

    private struct Made {
        // As asked, which every lease of the name compares with.
        var spec: NetworkSpec
        var network: VmnetNetwork
        var uplink: NetworkUplink
    }

    // A network a remake let go and could not make again, while leases still name it.
    private struct Lost {
        var spec: NetworkSpec
        var subnet: IPv4Subnet?
    }

    private struct State {
        var networks: [String: Made] = [:]
        var creating: [String: Creating] = [:]
        var lost: [String: Lost] = [:]
        var book = NetworkLeaseBook()
    }

    private let state = Mutex(State())
    private let uplink: @Sendable () -> NetworkUplink
    private let create: Create
    private let subnet: Subnet
    private let clock: any Clock<Duration>
    private let admissions = NetworkAdmissions()

    public convenience init(uplink: @escaping @Sendable () -> NetworkUplink = { .default }) {
        self.init(uplink: uplink) { spec in try await VmnetCalls.process.network(spec) }
    }

    init(
        uplink: @escaping @Sendable () -> NetworkUplink = { .default }, subnet: @escaping Subnet = { $0.subnet },
        clock: any Clock<Duration> = SuspendingClock(), create: @escaping Create
    ) {
        self.uplink = uplink
        self.create = create
        self.subnet = subnet
        self.clock = clock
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
            if let lost = state.lost[spec.name], lost.spec != spec {
                throw NetworkNameTaken(running: lost.spec)
            }
            // A shared network that names no external interface sends through the tunnel of the Mac's internet
            // route as it is made, at vmnet's MTU of 1500; its spec stays the one asked, which every lease of the name
            // compares with (ADR-0078 point 12, amended).
            let (create, uplink) = (create, uplink())
            let task = Task { try await create(spec.following(uplink)) }
            state.creating[spec.name] = Creating(spec: spec, uplink: uplink, task: task)
            state.book.wait(for: spec.name)
            return task
        }
        guard let task else { return try await admitted(lease) }
        let result = await task.result
        state.withLock { state in
            store(result, of: task, named: spec.name, in: &state)
            if case .success = result {
                state.book.lease(lease.id, name: spec.name)
            }
            if let name = state.book.endWait(for: spec.name) {
                drop(name, in: &state)
            }
        }
        if case .failure(let error) = result {
            throw Self.setupError(error)
        }
        return try await admitted(lease)
    }

    public func release(_ lease: NetworkLease) async {
        state.withLock { state in
            if let name = state.book.release(lease.id) {
                drop(name, in: &state)
            }
        }
    }

    public func networks(notMadeFor uplink: NetworkUplink) async -> [String] {
        state.withLock { state in
            let moved = state.networks.filter { $0.value.spec.followsUplink && $0.value.uplink != uplink }.keys
            let lost = state.lost.keys.filter { state.creating[$0] == nil }
            return Set(moved).union(lost).sorted()
        }
    }

    // vmnet refuses a second network on a subnet while an interface of the first runs, and takes it once the last
    // went, so the old network goes first: its machines left it, and its release has run or `releaseWait` passed.
    // Without the subnet, vmnet picks one.
    public func remake(_ name: String, for uplink: NetworkUplink) async throws -> NetworkRemake? {
        let (create, subnetOf, clock) = (create, subnet, clock)
        let tookAnother = Flag()
        let started = state.withLock { state -> Task<VmnetNetwork, any Error>? in
            guard state.creating[name] == nil, state.book.holds(name) else { return nil }
            let spec: NetworkSpec
            let old: IPv4Subnet?
            let released: ReleaseSignal?
            if let made = state.networks.removeValue(forKey: name) {
                (spec, old, released) = (made.spec, subnetOf(made.network), made.network.released)
            } else if let lost = state.lost[name] {
                (spec, old, released) = (lost.spec, lost.subnet, nil)
            } else {
                return nil
            }
            admissions.forget(name)
            var pinned = spec.following(uplink)
            pinned.subnet = pinned.subnet ?? old
            let task = Task {
                if let released {
                    _ = await released.wait(upTo: Self.releaseWait, on: clock)
                }
                do {
                    return try await create(pinned)
                } catch VmnetError.refused where pinned.subnet != spec.subnet {
                    tookAnother.set()
                    return try await create(spec.following(uplink))
                }
            }
            state.creating[name] = Creating(spec: spec, uplink: uplink, task: task)
            state.lost[name] = Lost(spec: spec, subnet: old)
            return task
        }
        guard let started else { return nil }
        let result = await started.result
        state.withLock { state in
            store(result, of: started, named: name, in: &state)
            if !state.book.holds(name) {
                drop(name, in: &state)
            }
        }
        if case .failure(let error) = result {
            throw Self.setupError(error)
        }
        return NetworkRemake(keptSubnet: !tookAnother.isSet)
    }

    // Only the task the name still waits on stores its network; a remake's failure leaves the name lost.
    private func store(
        _ result: Result<VmnetNetwork, any Error>, of task: Task<VmnetNetwork, any Error>, named name: String,
        in state: inout State
    ) {
        guard let creating = state.creating[name], creating.task == task else { return }
        state.creating[name] = nil
        if case .success(let network) = result {
            state.networks[name] = Made(spec: creating.spec, network: network, uplink: creating.uplink)
            state.lost[name] = nil
        }
    }

    private func drop(_ name: String, in state: inout State) {
        state.networks[name] = nil
        state.lost[name] = nil
        admissions.forget(name)
    }

    private static func setupError(_ error: any Error) -> any Error {
        (error as? VmnetError).map { NetworkSetupError($0.problem(at: .sharedNetwork)) } ?? error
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
        let network = state.withLock { state in
            state.book.name(of: lease.id).flatMap { state.networks[$0]?.network }
        }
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

// Set once, as by a remake that left the subnet to vmnet.
private final class Flag: Sendable {
    private let value = Mutex(false)

    func set() {
        value.withLock { $0 = true }
    }

    var isSet: Bool {
        value.withLock { $0 }
    }
}
