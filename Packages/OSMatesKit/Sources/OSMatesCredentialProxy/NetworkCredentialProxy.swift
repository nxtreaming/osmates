import Foundation
import Network
import OSMatesApplication
import OSMatesDomain
import Security
import Synchronization

// osmatesd's credential listeners (ADR-0160 points 5, 6 and 12). Network fixes a listener's identity when it is made,
// so each machine with grants has a TLS listener on 127.0.0.1 with a leaf for its hosts, and a new leaf means a new
// listener on a new port while the old one drains. A connection starts its handshake only once the machine's worker
// admitted its source port, and is closed before a request is read if its server name is not the admitted host or it
// chose a protocol other than HTTP/1.1.
public final class NetworkCredentialProxy: CredentialProxy, @unchecked Sendable {
    public struct Timing: Sendable {
        public var admission = CredentialPlan.admissionWait
        public var drain = CredentialPlan.drain
        public var handshake = Duration.seconds(30)
        public var connections = 256
        var exchange = ProxyExchange.Timing()

        public init() {}
    }

    public let exchanges: AsyncStream<CredentialExchange>
    private let continuation: AsyncStream<CredentialExchange>.Continuation
    private let authorityStore: KeychainAuthority
    private let connector: any UpstreamConnecting
    private let timing: Timing
    private let now: @Sendable () -> Date
    private let queue = DispatchQueue(label: "com.osmates.credential-proxy")
    private let machines = ProxyMachines()

    public init(
        authority: KeychainAuthority, connector: any UpstreamConnecting = NetworkUpstream(), timing: Timing = Timing(),
        now: @escaping @Sendable () -> Date = { .now }
    ) {
        authorityStore = authority
        self.connector = connector
        self.timing = timing
        self.now = now
        (exchanges, continuation) = AsyncStream.makeStream(
            of: CredentialExchange.self, bufferingPolicy: .bufferingNewest(256))
    }

    deinit {
        continuation.finish()
    }

    public func authority() async throws -> CredentialAuthority {
        let loaded = try authorityStore.load()
        return CredentialAuthority(certificate: loaded.certificate, revocationList: loaded.revocationList)
    }

    public func serve(_ plan: CredentialPlan) async throws -> CredentialListener {
        let hosts = plan.hosts
        guard !hosts.isEmpty else { throw ServiceError.invalidInput("A credential listener serves at least one host.") }
        let served = ProxyPlan(entries: plan.entries, policy: plan.policy)
        let renewalLine = now().addingTimeInterval(CredentialPlan.renewal.timeInterval)
        if let kept = await machines.update(
            plan.machine, hosts: hosts, gateway: plan.gateway, plan: served, after: renewalLine)
        {
            return kept
        }
        let names = Array(Set(hosts.map(\.name))).sorted()
        let leaf: KeychainAuthority.Leaf
        do {
            leaf = try authorityStore.leaf(
                for: names, gateway: plan.gateway, lifetime: CredentialPlan.leafLifetime.timeInterval)
        } catch {
            throw ServiceError.controlFailed("The credential authority could not issue a certificate: \(error)")
        }
        let listener = try await listen(machine: plan.machine, leaf: leaf, hosts: hosts)
        let replaced = await machines.replace(
            plan.machine, with: listener, hosts: hosts, gateway: plan.gateway, plan: served)
        for old in replaced { drain(old) }
        return CredentialListener(port: listener.port, hosts: hosts, leafEnds: leaf.notAfter)
    }

    public func stop(machine: VirtualMachineID) async {
        for listener in await machines.remove(machine) {
            listener.close()
        }
    }

    public func admit(sourcePort: UInt16, host: CredentialHost, machine: VirtualMachineID) async throws {
        guard await machines.admit(sourcePort, host: host, machine: machine, until: .now + timing.admission) else {
            throw ServiceError.invalidInput("\(host) is not served for the machine.")
        }
    }

    // MARK: - Listeners

    private func listen(machine: VirtualMachineID, leaf: KeychainAuthority.Leaf, hosts: [CredentialHost]) async throws
        -> ServedListener
    {
        let tls = NWProtocolTLS.Options()
        let security = tls.securityProtocolOptions
        sec_protocol_options_set_local_identity(security, leaf.identity)
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        sec_protocol_options_add_tls_application_protocol(security, "http/1.1")
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.allowLocalEndpointReuse = false
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw ServiceError.controlFailed("osmatesd could not listen on 127.0.0.1: \(error)")
        }
        let served = ServedListener(listener: listener, hosts: hosts, leafEnds: leaf.notAfter)
        listener.newConnectionHandler = { [weak self, weak served] connection in
            guard let self, let served else { return connection.forceCancel() }
            Task { await self.accept(connection, machine: machine, listener: served) }
        }
        served.port = try await Self.ready(listener, queue: queue)
        return served
    }

    private static func ready(_ listener: NWListener, queue: DispatchQueue) async throws -> UInt16 {
        let settled = Mutex(false)
        return try await withCheckedThrowingContinuation { continuation in
            @Sendable func settle(_ result: Result<UInt16, ServiceError>) {
                guard
                    settled.withLock({ settled in
                        defer { settled = true }
                        return !settled
                    })
                else { return }
                if case .failure = result { listener.cancel() }
                continuation.resume(with: result)
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard let port = listener.port?.rawValue else {
                        return settle(.failure(.controlFailed("The credential listener has no port.")))
                    }
                    settle(.success(port))
                case .failed(let error), .waiting(let error):
                    settle(.failure(.controlFailed("The credential listener failed: \(error)")))
                case .cancelled:
                    settle(.failure(.controlFailed("The credential listener was cancelled.")))
                default:
                    break
                }
            }
            listener.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 10) {
                settle(.failure(.controlFailed("The credential listener did not start within 10 seconds.")))
            }
        }
    }

    // The old listener takes nothing new; its connections end by themselves, or at the drain's end.
    private func drain(_ listener: ServedListener) {
        listener.listener.cancel()
        queue.asyncAfter(deadline: .now() + timing.drain.timeInterval) { listener.close() }
    }

    // MARK: - Connections

    private func accept(_ connection: NWConnection, machine: VirtualMachineID, listener: ServedListener) async {
        guard case .hostPort(.ipv4(let address), let port) = connection.endpoint, address == .loopback,
            listener.add(connection, limit: timing.connections)
        else { return connection.forceCancel() }
        defer { listener.remove(connection) }
        guard let host = await machines.admission(for: port.rawValue, machine: machine, wait: timing.admission),
            listener.hosts.contains(host)
        else { return connection.forceCancel() }
        guard await Self.handshake(connection, queue: queue, within: timing.handshake),
            let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
            Self.serves(serverName: Self.serverName(metadata.securityProtocolMetadata), host),
            Self.negotiatedProtocol(metadata.securityProtocolMetadata).map({ $0 == "http/1.1" }) ?? true
        else { return connection.forceCancel() }
        let machines = machines
        let continuation = continuation
        let exchange = ProxyExchange(
            guest: ConnectionChannel(connection, queue: queue), host: host, machine: machine,
            plan: { await machines.plan(of: machine) },
            grantEnd: { await machines.grantEnd(of: $0, on: host, machine: machine) }, connector: connector,
            emit: { continuation.yield($0) }, timing: timing.exchange)
        await exchange.run()
    }

    private static func handshake(_ connection: NWConnection, queue: DispatchQueue, within limit: Duration) async
        -> Bool
    {
        let settled = Mutex(false)
        return await withCheckedContinuation { continuation in
            @Sendable func settle(_ ready: Bool) {
                guard
                    settled.withLock({ settled in
                        defer { settled = true }
                        return !settled
                    })
                else { return }
                connection.stateUpdateHandler = nil
                continuation.resume(returning: ready)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: settle(true)
                case .failed, .cancelled, .waiting: settle(false)
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + limit.timeInterval) { settle(false) }
        }
    }

    // The copies the caller frees, which replace the deprecated getters (SecProtocolMetadata.h).
    // The hello's name as the worker routed it, without case or one trailing dot.
    static func serves(serverName: String?, _ host: CredentialHost) -> Bool {
        serverName.map { CredentialHost.name(of: $0) } == host.name
    }

    static func serverName(_ metadata: sec_protocol_metadata_t) -> String? {
        guard let name = sec_protocol_metadata_copy_server_name(metadata) else { return nil }
        defer { free(UnsafeMutableRawPointer(mutating: name)) }
        return String(cString: name)
    }

    static func negotiatedProtocol(_ metadata: sec_protocol_metadata_t) -> String? {
        guard let name = sec_protocol_metadata_copy_negotiated_protocol(metadata) else { return nil }
        defer { free(UnsafeMutableRawPointer(mutating: name)) }
        return String(cString: name)
    }
}

// One listener and the connections it took.
final class ServedListener: @unchecked Sendable {
    let listener: NWListener
    let hosts: [CredentialHost]
    let leafEnds: Date
    var port: UInt16 = 0
    private let connections = Mutex<(open: [ObjectIdentifier: NWConnection], closed: Bool)>(([:], false))

    init(listener: NWListener, hosts: [CredentialHost], leafEnds: Date) {
        self.listener = listener
        self.hosts = hosts
        self.leafEnds = leafEnds
    }

    func add(_ connection: NWConnection, limit: Int) -> Bool {
        connections.withLock { state in
            guard !state.closed, state.open.count < limit else { return false }
            state.open[ObjectIdentifier(connection)] = connection
            return true
        }
    }

    func remove(_ connection: NWConnection) {
        _ = connections.withLock { $0.open.removeValue(forKey: ObjectIdentifier(connection)) }
    }

    // The listener and every connection it took end at once.
    func close() {
        listener.cancel()
        let open = connections.withLock { state -> [NWConnection] in
            state.closed = true
            defer { state.open = [:] }
            return Array(state.open.values)
        }
        for connection in open { connection.forceCancel() }
    }
}

// The machines served: each one's plan, its current listener and those draining, and the source ports its worker
// admitted.
actor ProxyMachines {
    private struct Served {
        var plan: ProxyPlan
        var hosts: [CredentialHost]
        var gateway: OSMatesDomain.IPAddress
        var current: ServedListener
        var draining: [ServedListener] = []
        var admitted: [UInt16: (host: CredentialHost, until: ContinuousClock.Instant)] = [:]
        var waiting: [UInt16: CheckedContinuation<CredentialHost?, Never>] = [:]
    }

    private var machines: [VirtualMachineID: Served] = [:]
    // Told at each change of their machine's plan.
    private var watchers: [VirtualMachineID: [UUID: AsyncStream<Void>.Continuation]] = [:]

    // The plan changes in place while the hosts, the gateway and the leaf stay; nil when a new listener is needed.
    func update(
        _ machine: VirtualMachineID, hosts: [CredentialHost], gateway: OSMatesDomain.IPAddress, plan: ProxyPlan,
        after line: Date
    ) -> CredentialListener? {
        guard var served = machines[machine], served.hosts == hosts, served.gateway == gateway,
            served.current.leafEnds > line
        else { return nil }
        served.plan = plan
        machines[machine] = served
        tellWatchers(of: machine)
        return CredentialListener(port: served.current.port, hosts: hosts, leafEnds: served.current.leafEnds)
    }

    // The listeners that stop taking connections.
    func replace(
        _ machine: VirtualMachineID, with listener: ServedListener, hosts: [CredentialHost],
        gateway: OSMatesDomain.IPAddress,
        plan: ProxyPlan
    ) -> [ServedListener] {
        guard var served = machines[machine] else {
            machines[machine] = Served(plan: plan, hosts: hosts, gateway: gateway, current: listener)
            return []
        }
        let old = served.current
        served.draining.append(old)
        served.current = listener
        served.hosts = hosts
        served.gateway = gateway
        served.plan = plan
        machines[machine] = served
        tellWatchers(of: machine)
        return [old]
    }

    func remove(_ machine: VirtualMachineID) -> [ServedListener] {
        guard let served = machines.removeValue(forKey: machine) else { return [] }
        tellWatchers(of: machine)
        for waiter in served.waiting.values { waiter.resume(returning: nil) }
        return [served.current] + served.draining
    }

    func plan(of machine: VirtualMachineID) -> ProxyPlan? {
        machines[machine]?.plan
    }

    // Returns once a credential of `used` is no longer granted for `host`, by its end's time or a change of the plan, or
    // the caller is cancelled.
    func grantEnd(of used: Set<CredentialID>, on host: CredentialHost, machine: VirtualMachineID) async {
        let id = UUID()
        defer {
            watchers[machine]?[id] = nil
            if watchers[machine]?.isEmpty == true { watchers[machine] = nil }
        }
        while !Task.isCancelled {
            // A cancelled wait ends its stream, so each has its own.
            let (changes, change) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
            watchers[machine, default: [:]][id] = change
            guard let wait = grantLeft(of: used, on: host, machine: machine, at: .now) else { return }
            await Self.wait(for: changes, atMost: wait)
        }
    }

    // How long every one of them still holds, a day at most; nil once one doesn't.
    private func grantLeft(
        of used: Set<CredentialID>, on host: CredentialHost, machine: VirtualMachineID, at date: Date
    ) -> Duration? {
        let entries = machines[machine]?.plan.entries.map { $0.asOf(date) } ?? []
        var left: TimeInterval = 24 * 60 * 60
        for credential in used {
            guard
                let entry = entries.first(where: {
                    $0.credential == credential && $0.isActive && $0.hosts.contains(host)
                })
            else { return nil }
            left = min(left, entry.expires?.timeIntervalSince(date) ?? left)
        }
        return .seconds(left)
    }

    private static func wait(for changes: AsyncStream<Void>, atMost limit: Duration) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { for await _ in changes { return } }
            group.addTask { try? await Task.sleep(for: limit) }
            await group.next()
            group.cancelAll()
        }
    }

    private func tellWatchers(of machine: VirtualMachineID) {
        for watcher in watchers[machine, default: [:]].values { watcher.yield() }
    }

    func admit(_ port: UInt16, host: CredentialHost, machine: VirtualMachineID, until: ContinuousClock.Instant)
        -> Bool
    {
        guard var served = machines[machine], served.hosts.contains(host) else { return false }
        if let waiter = served.waiting.removeValue(forKey: port) {
            machines[machine] = served
            waiter.resume(returning: host)
            return true
        }
        served.admitted = served.admitted.filter { $0.value.until > .now }
        served.admitted[port] = (host, until)
        machines[machine] = served
        return true
    }

    // The host the worker admitted the port for, waiting for its word at most `wait`; each admission serves once.
    func admission(for port: UInt16, machine: VirtualMachineID, wait: Duration) async -> CredentialHost? {
        guard machines[machine] != nil else { return nil }
        if let admitted = machines[machine]?.admitted.removeValue(forKey: port) {
            return admitted.until > .now ? admitted.host : nil
        }
        guard machines[machine]?.waiting[port] == nil else { return nil }
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: wait)
            await self?.expire(port, machine: machine)
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { continuation in
            machines[machine]?.waiting[port] = continuation
        }
    }

    private func expire(_ port: UInt16, machine: VirtualMachineID) {
        machines[machine]?.waiting.removeValue(forKey: port)?.resume(returning: nil)
    }
}
