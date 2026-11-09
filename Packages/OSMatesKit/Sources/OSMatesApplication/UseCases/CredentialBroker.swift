import Foundation
import OSMatesDomain

// The credential listeners of running machines (ADR-0160 points 5, 6 and 12). It builds each machine's plan, with the
// values of active grants only and the hosts its policy allows, serves it through `CredentialProxy`, renews a leaf 7
// days before it ends and says when a timed grant ends. It writes no configuration and never talks to a worker: the
// supervisor records what it reports and sends the routes on.
public actor CredentialBroker {
    public enum Notice: Hashable, Sendable {
        // The machine's leaf ends within the renewal: served again in the machine's turn, it gets a new listener.
        case routes(VirtualMachineID)
        // A timed grant's end came; the supervisor records it.
        case expired(VirtualMachineID, CredentialID)
        // Records for the machine's egress log, without a value.
        case records(VirtualMachineID, [EgressRecord])
    }

    private struct Served {
        var configuration: MachineConfiguration
        var gateway: IPAddress
        var listener: CredentialListener
        var routes: CredentialRoutes
        var names: [CredentialID: String]
        var timer: Task<Void, Never>?
        // Grants whose end was reported, so that each is reported once.
        var reported: Set<CredentialID> = []
    }

    public nonisolated let notices: AsyncStream<Notice>
    private let continuation: AsyncStream<Notice>.Continuation
    private let proxy: any CredentialProxy
    private let credentials: CredentialLibrary
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void
    private var served: [VirtualMachineID: Served] = [:]
    // Gateways the workers reported, which a grant made later serves on.
    private var gateways: [VirtualMachineID: IPAddress] = [:]
    private var exchanges: Task<Void, Never>?

    public init(
        proxy: any CredentialProxy, credentials: CredentialLibrary, now: @escaping @Sendable () -> Date = { .now },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.proxy = proxy
        self.credentials = credentials
        self.now = now
        self.sleep = sleep
        (notices, continuation) = AsyncStream.makeStream(of: Notice.self)
    }

    deinit {
        exchanges?.cancel()
        for machine in served.values { machine.timer?.cancel() }
        continuation.finish()
    }

    // Reads the proxy's exchanges for as long as the broker lives.
    public func start() {
        guard exchanges == nil else { return }
        let stream = proxy.exchanges
        exchanges = Task { [weak self] in
            for await exchange in stream {
                await self?.take(exchange)
            }
        }
    }

    private func take(_ exchange: CredentialExchange) {
        guard exchange.isRecorded else { return }
        let names = served[exchange.machine]?.names ?? [:]
        continuation.yield(.records(exchange.machine, [exchange.record(names: names)]))
    }

    // The machine's routes as the configuration's grants have them, on `gateway` or the one its worker reported; nil,
    // with its listener stopped, when it has no grant or no gateway yet.
    @discardableResult
    public func serve(_ configuration: MachineConfiguration, gateway: IPAddress? = nil) async throws
        -> CredentialRoutes?
    {
        let id = configuration.id
        if let gateway { gateways[id] = gateway }
        guard let gateway = gateways[id], !configuration.grants.isEmpty else {
            await stop(serving: id)
            return nil
        }
        let (entries, names) = try await plan(of: configuration)
        guard entries.contains(where: { !$0.uses.isEmpty }) else {
            await stop(serving: id)
            return nil
        }
        let plan = CredentialPlan(machine: id, gateway: gateway, entries: entries, policy: configuration.egressPolicy)
        let listener = try await proxy.serve(plan)
        let authority = try await proxy.authority()
        let routes = CredentialRoutes(
            port: listener.port, hosts: listener.hosts, authority: authority.certificate,
            revocationList: authority.revocationList)
        served[id]?.timer?.cancel()
        let reported = served[id]?.reported.intersection(Set(entries.filter { !$0.isActive }.map(\.credential)))
        served[id] = Served(
            configuration: configuration, gateway: gateway, listener: listener, routes: routes, names: names,
            reported: reported ?? [])
        schedule(id)
        return routes
    }

    // The certificate a guest trusts, made on the first call.
    public func authority() async throws -> CredentialAuthority {
        try await proxy.authority()
    }

    public func routes(of machine: VirtualMachineID) -> CredentialRoutes? {
        served[machine]?.routes
    }

    public func gateway(of machine: VirtualMachineID) -> IPAddress? {
        gateways[machine]
    }

    // Only a host the machine's listener serves.
    public func admit(sourcePort: UInt16, host: CredentialHost, machine: VirtualMachineID) async throws {
        guard let served = served[machine], served.listener.hosts.contains(host) else {
            throw ServiceError.invalidInput("\(host) is not a credential host of the machine.")
        }
        try await proxy.admit(sourcePort: sourcePort, host: host, machine: machine)
    }

    // The machine's run ended: its listener, its values and its gateway go.
    public func stop(_ machine: VirtualMachineID) async {
        gateways[machine] = nil
        await stop(serving: machine)
    }

    private func stop(serving machine: VirtualMachineID) async {
        let was = served.removeValue(forKey: machine)
        was?.timer?.cancel()
        if was != nil {
            await proxy.stop(machine: machine)
        }
    }

    // Each grant with the hosts the machine's policy allows; a value only for an active grant.
    private func plan(of configuration: MachineConfiguration) async throws
        -> (entries: [CredentialPlanEntry], names: [CredentialID: String])
    {
        let date = now()
        var entries: [CredentialPlanEntry] = []
        var names: [CredentialID: String] = [:]
        for grant in configuration.grants {
            guard let definition = try await credentials.definition(grant.credential) else { continue }
            names[definition.id] = definition.name
            let uses = definition.uses.filter { configuration.egressPolicy.allows($0.host) }
            let active = grant.isActive(at: date)
            let value = active ? try await credentials.value(of: grant.credential) : nil
            var expires: Date?
            if case .at(let end) = grant.expiry { expires = end }
            entries.append(
                CredentialPlanEntry(
                    credential: definition.id, name: definition.name, placeholder: grant.placeholder, uses: uses,
                    value: value, expires: expires))
        }
        return (entries, names)
    }

    // The next of a timed grant's end and the leaf's renewal.
    private func schedule(_ machine: VirtualMachineID) {
        guard let current = served[machine] else { return }
        let date = now()
        let renewal = current.listener.leafEnds.addingTimeInterval(-CredentialPlan.renewal.timeInterval)
        var next: (at: Date, expiring: [CredentialID])? = (renewal, [])
        for grant in current.configuration.grants
        where grant.ended == nil && !current.reported.contains(grant.credential) {
            guard case .at(let end) = grant.expiry else { continue }
            if end <= date {
                report(grant.credential, of: machine)
                continue
            }
            if let soonest = next, end < soonest.at {
                next = (end, [grant.credential])
            } else if let soonest = next, end == soonest.at {
                next = (end, soonest.expiring + [grant.credential])
            }
        }
        guard let next else { return }
        let wait = max(0, next.at.timeIntervalSince(date))
        let sleep = sleep
        served[machine]?.timer = Task { [weak self] in
            do {
                try await sleep(.seconds(wait))
            } catch {
                return
            }
            await self?.due(machine, expiring: next.expiring)
        }
    }

    private func due(_ machine: VirtualMachineID, expiring: [CredentialID]) async {
        guard served[machine] != nil else { return }
        if expiring.isEmpty {
            served[machine]?.timer = nil
            continuation.yield(.routes(machine))
            return
        }
        for credential in expiring {
            report(credential, of: machine)
        }
        schedule(machine)
    }

    private func report(_ credential: CredentialID, of machine: VirtualMachineID) {
        guard served[machine]?.reported.insert(credential).inserted == true else { return }
        continuation.yield(.expired(machine, credential))
    }
}
