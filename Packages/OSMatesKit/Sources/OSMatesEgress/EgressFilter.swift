import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// A machine's filter, one a worker for the machine's run, in front of vmnet's NAT (ADR-0086 decisions 2 and 9 to 14),
// which keeps the guest off the Mac's loopback in every mode (ADR-0153).
// Each link the worker binds gets a port of it; a rebind's new port keeps the policy and the names, and ends the old
// port's flows. A frame's decision runs inline on the thread that hands it over, with the state locked once a batch;
// what waits, the Mac's resolver, the relay, the listeners and the records, runs on the filter's own queue.
public final class EgressFilter: EgressControl, @unchecked Sendable {
    // What the network of a port gives the filter.
    public struct Network: Sendable {
        public var guestMAC: MACAddress
        // Retained so a different network cannot reuse its object identity.
        public var identity: (any AnyObject & Sendable)?
        // The Mac's address on the network, which DHCP names the gateway and its DNS proxy.
        public var gateway: IPv4Address?
        public var subnet: IPv4Subnet?
        public var gatewayIPv6: IPv6Address?
        public var ipv6Prefix: IPRange?
        // Nil: the first DHCP server reply's source, which the guard pins for the port.
        public var gatewayMAC: MACAddress?
        // A host-only network reaches no further than the Mac: the HTTP relay and the Mac's resolver, which would, are
        // not used on it.
        public var mode: NetworkSpec.Mode
        // The Mac's addresses from a read that succeeded, which a port is never made without.
        public var hostRead: HostAddressRead

        public init(
            guestMAC: MACAddress, gateway: IPv4Address? = nil, subnet: IPv4Subnet? = nil,
            gatewayIPv6: IPv6Address? = nil, ipv6Prefix: IPRange? = nil, gatewayMAC: MACAddress? = nil,
            mode: NetworkSpec.Mode = .shared, hostRead: HostAddressRead,
            identity: (any AnyObject & Sendable)? = nil
        ) {
            self.guestMAC = guestMAC
            self.identity = identity
            self.gateway = gateway
            self.subnet = subnet
            self.gatewayIPv6 = gatewayIPv6
            self.ipv6Prefix = ipv6Prefix
            self.gatewayMAC = gatewayMAC
            self.mode = mode
            self.hostRead = hostRead
        }

        func hasSameIdentity(as other: Network) -> Bool {
            identity != nil && identity === other.identity && guestMAC == other.guestMAC
                && gateway == other.gateway && subnet == other.subnet && gatewayIPv6 == other.gatewayIPv6
                && ipv6Prefix == other.ipv6Prefix && gatewayMAC == other.gatewayMAC && mode == other.mode
        }

        var hostAddresses: HostAddresses {
            HostAddresses(
                hostRead.interfaces,
                gateways: [gateway.map(IPAddress.ipv4), gatewayIPv6.map(IPAddress.ipv6)].compactMap(\.self))
        }

        var bridgeBroadcasts: [UInt32] {
            guard let gateway else { return [] }
            return hostAddresses.bridgeBroadcasts(
                holding: gateway,
                subnet: subnet.flatMap { IPRange(address: .ipv4($0.address), prefixLength: $0.prefixLength) }
            ).sorted()
        }
    }

    // A port for a link, which passes nothing until `activate` makes it the filter's current one; the port before it
    // stops then, with its flows. A Virtualization.framework run activates the port of the attachment its device
    // takes, so a link made and not used never takes the filter (ADR-0086 decision 2).
    public struct MadePort: Sendable {
        public let link: FrameLink
        public let activate: @Sendable () -> Void
    }

    public struct Limits: Sendable {
        public var repliesPerSecond = 100
        public var recordsPerSecond = 200
        public var injectedQueue = 256
        public var awaitingRoute = 64

        public init() {}
    }

    static let isolationWait: UInt64 = 30 * 1_000_000_000
    // Under the 1 s a guest waits before it sends its SYN again (RFC 6298 2).
    static let routeWait: UInt64 = 500_000_000

    let machine: VirtualMachineID
    let resolver: any NameResolving
    let routeMTU: any HostRouteMTU
    let clock: @Sendable () -> UInt64
    let limits: Limits
    let queue = DispatchQueue(label: "com.osmates.egress.filter", qos: .userInitiated)
    let state: Mutex<State>
    public let records: AsyncStream<[EgressRecord]>
    private let continuation: AsyncStream<[EgressRecord]>.Continuation
    public let gateways: AsyncStream<IPAddress>
    private let gatewayContinuation: AsyncStream<IPAddress>.Continuation
    private let timer: DispatchSourceTimer
    // The listeners the diverts of the current port reach, which a newer port's replace; none once the filter stopped.
    let listeners = Mutex<(current: DivertListeners?, generation: Int, stopped: Bool)>((nil, 0, false))
    private let makeListeners: MakeListeners?

    typealias MakeListeners = @Sendable (EgressFilter, Network, _ generation: Int) -> DivertListeners?

    public convenience init(
        machine: VirtualMachineID, resolver: any NameResolving, routeMTU: any HostRouteMTU,
        clock: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }, limits: Limits = Limits(),
        listens: Bool = true
    ) {
        let makeListeners: MakeListeners = { filter, network, generation in
            DivertListeners(filter: filter, network: network, generation: generation)
        }
        self.init(
            machine: machine, resolver: resolver, routeMTU: routeMTU, clock: clock, limits: limits,
            makeListeners: listens ? makeListeners : nil)
    }

    init(
        machine: VirtualMachineID, resolver: any NameResolving, routeMTU: any HostRouteMTU,
        clock: @escaping @Sendable () -> UInt64, limits: Limits, makeListeners: MakeListeners?
    ) {
        self.machine = machine
        self.resolver = resolver
        self.routeMTU = routeMTU
        self.clock = clock
        self.limits = limits
        state = Mutex(State())
        (records, continuation) = AsyncStream.makeStream(of: [EgressRecord].self, bufferingPolicy: .bufferingNewest(64))
        (gateways, gatewayContinuation) = AsyncStream.makeStream(
            of: IPAddress.self, bufferingPolicy: .bufferingNewest(4))
        self.makeListeners = makeListeners
        timer = DispatchSource.makeTimerSource(queue: queue)
        let interval = DispatchTimeInterval.nanoseconds(Int(DNSLookupBudget.tickInterval / .nanoseconds(1)))
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
    }

    deinit {
        timer.cancel()
        continuation.finish()
        gatewayContinuation.finish()
    }

    struct State {
        var policy = CompiledPolicy(.blocked)
        var flows = FlowTable()
        var names = NameMap()
        var forwarder = DNSForwarder()
        var guardian: LinkGuard?
        var network: Network?
        // From the newest read; the static never set alone until a port brings one.
        var hostRead = HostAddressRead(sequence: 0, interfaces: [])
        var hosts = CompiledHosts(HostAddresses([]))
        var generation = 0
        var toGuest: [[UInt8]] = []
        var diverts: [DivertKey: DivertEntry] = [:]
        var listenerPorts: [Bool: UInt16] = [:]
        var allowed = 0
        var refused = 0
        var pending: [EgressRecord] = []
        var refusals: [String: (record: EgressRecord, count: Int)] = [:]
        var recordSecond: UInt64 = 0
        var recordsThisSecond = 0
        var suppressed = 0
        var replySecond: UInt64 = 0
        var repliesThisSecond = 0
        var unansweredSince: UInt64?
        var awaitingRoute: [AwaitingRoute] = []
        var lookingUp: [HostAddress: UInt64] = [:]
        var stopped = false
        var port = WeakPort()
        // Where TLS flows to granted hosts go, and how each is admitted there (ADR-0160).
        var credentials: CredentialRoutes?
        var admit: CredentialAdmission?
    }

    // MARK: - EgressControl

    public func apply(_ policy: EgressPolicy) {
        let now = clock()
        let resets = state.withLock { state -> [[UInt8]] in
            state.policy = CompiledPolicy(policy)
            return endRefusedFlows(&state, now: now)
        }
        send(resets)
    }

    public func status() -> EgressFilterStatus {
        let now = clock()
        return state.withLock { state in
            EgressFilterStatus(
                allowed: state.allowed, refused: state.refused, upstreamSilent: state.forwarder.upstreamSilent,
                isolated: state.unansweredSince.map { now &- $0 > Self.isolationWait } ?? false)
        }
    }

    // A newer read re-decides live flows; an older one changes nothing (ADR-0153 point 7).
    public func updateHostAddresses(_ read: HostAddressRead) {
        let now = clock()
        let resets = state.withLock { state -> [[UInt8]] in
            guard read.sequence > state.hostRead.sequence else { return [] }
            let changed = read.interfaces != state.hostRead.interfaces
            state.hostRead = read
            guard changed, var network = state.network else { return [] }
            network.hostRead = read
            state.network = network
            state.hosts = CompiledHosts(network.hostAddresses)
            state.guardian?.broadcasts = network.bridgeBroadcasts
            return endRefusedFlows(&state, now: now, policyChanged: false)
        }
        send(resets)
    }

    // MARK: - Ports

    // The guest's side of a new link through the filter to `upstream`. Its read joins the filter as the monitor's do.
    public func port(network: Network, upstream: FrameLink) -> MadePort {
        updateHostAddresses(network.hostRead)
        let port = Port(filter: self, upstream: upstream)
        let link = FrameLink(
            maximumFrameSize: upstream.maximumFrameSize,
            write: { frames in port.fromGuest(frames) },
            read: { buffers in port.toGuest(buffers) },
            onReadable: { handler in port.onReadable(handler) },
            stop: { port.stop() })
        return MadePort(link: link) { [weak self] in self?.activate(port, network: network) }
    }

    // A join that waited past the run's end can still activate its port (ADR-0086 decision 7).
    private func activate(_ port: Port, network: Network) {
        let now = clock()
        let generation = state.withLock { state -> Int? in
            guard !state.stopped else { return nil }
            state.generation += 1
            var network = network
            network.hostRead = state.hostRead
            let previous = state.network.flatMap { network.hasSameIdentity(as: $0) ? state.guardian : nil }
            state.network = network
            let subnet = network.subnet.map {
                AddressRange(address: .v4($0.address.value), prefixLength: $0.prefixLength)
            }
            state.guardian = LinkGuard(
                guestMAC: MAC(network.guestMAC), gateway: network.gateway?.value,
                macMAC: network.gatewayMAC.map(MAC.init), subnet: subnet,
                prefixes: network.ipv6Prefix.map { [AddressRange($0)] } ?? [])
            if let previous { state.guardian?.inheritIdentity(from: previous) }
            state.guardian?.broadcasts = network.bridgeBroadcasts
            state.hosts = CompiledHosts(network.hostAddresses)
            state.toGuest = []
            state.diverts = [:]
            state.listenerPorts = [:]
            state.awaitingRoute = []
            state.forwarder.forget()
            state.unansweredSince = nil
            port.begin(state.generation)
            state.port = WeakPort(port: port)
            recordEnds(state.flows.removeAll(), &state, now: now)
            return state.generation
        }
        guard let generation else { return }
        if let gateway = network.gateway.map(IPAddress.ipv4) ?? network.gatewayIPv6.map(IPAddress.ipv6) {
            gatewayContinuation.yield(gateway)
        }
        let made = makeListeners?(self, network, generation)
        let replaced = listeners.withLock { listeners -> DivertListeners? in
            guard !listeners.stopped, generation > listeners.generation else { return made }
            defer { listeners = (made, generation, false) }
            return listeners.current
        }
        replaced?.stop()
    }

    // The run's end: every port's flows end, the listeners close with the connections they took, nothing passes, the
    // tables empty, and `records` finishes with the last ones, the refusals of a second not yet over among them.
    public func stop() {
        let now = clock()
        let stops = state.withLock { state -> Bool in
            guard !state.stopped else { return false }
            state.stopped = true
            state.generation += 1
            releaseRefusals(&state)
            state.names = NameMap()
            state.forwarder.forget()
            state.diverts = [:]
            state.toGuest = []
            state.awaitingRoute = []
            recordEnds(state.flows.removeAll(), &state, now: now)
            return true
        }
        guard stops else { return }
        let listening = listeners.withLock { listeners -> DivertListeners? in
            defer { listeners = (nil, listeners.generation, true) }
            return listeners.current
        }
        listening?.stop()
        // On the queue, so that a tick under way puts its records out first.
        queue.sync {
            timer.cancel()
            flush(last: true)
        }
        continuation.finish()
        gatewayContinuation.finish()
    }

    // MARK: - Credential routes

    // A datagram flow to a host the routes now grant ends, so that its next datagram is refused as a new flow's.
    public func setCredentialRoutes(_ routes: CredentialRoutes?, admit: CredentialAdmission?) {
        let now = clock()
        state.withLock { state in
            state.credentials = routes
            state.admit = routes == nil ? nil : admit
            let granted = state.flows.flows.filter { key, flow in
                key.protocolNumber == IPProtocol.udp && flow.fromGuest && flow.decision == .allowed
                    && credentialHost(
                        port: key.remotePort, names: state.names.names(for: key.remote, at: now), state) != nil
            }
            for key in granted.keys { state.flows[key] = nil }
            recordEnds(granted.map { ($0.key, $0.value) }, &state, now: now)
        }
    }

    var credentialRoutes: CredentialRoutes? {
        state.withLock { $0.stopped ? nil : $0.credentials }
    }

    // Whether osmatesd took the flow from `sourcePort` on 127.0.0.1 as the guest's to `host`.
    func admitCredential(sourcePort: UInt16, host: CredentialHost) async -> Bool {
        guard let admit = state.withLock({ $0.stopped ? nil : $0.admit }) else { return false }
        do {
            try await admit(sourcePort, host)
            return true
        } catch {
            return false
        }
    }

    // A granted host whose address the worker's DNS answered with, on that host's port: a SYN there is diverted, and
    // a datagram refused (ADR-0160 point 5).
    private func credentialHost(port: UInt16, names: [DomainName], _ state: State) -> DomainName? {
        guard let routes = state.credentials, routes.ports.contains(port), state.network?.mode != .hostOnly
        else { return nil }
        return names.first { routes.routes(CredentialHost(name: $0.text, port: port)) }
    }

    // MARK: - Frames from the guest

    // What goes upstream, in the guest's order: a frame as it came, or one the filter wrote.
    struct Batch {
        enum Output {
            case original(Int)
            case replaced(Int)
        }

        var outputs: [Output] = []
        var replaced: [[UInt8]] = []
        var injected: [[UInt8]] = []

        mutating func add(_ frame: [UInt8]) {
            outputs.append(.replaced(replaced.count))
            replaced.append(frame)
        }
    }

    func fromGuest(_ frames: [UnsafeRawBufferPointer], generation: Int) -> (Batch, Bool) {
        let now = clock()
        return state.withLock { state in
            var batch = Batch()
            guard state.generation == generation, !state.stopped else { return (batch, false) }
            for (index, frame) in frames.enumerated() {
                switch decideFromGuest(frame, &state, now: now, injected: &batch.injected) {
                case .pass: batch.outputs.append(.original(index))
                case .drop: break
                case .replace(let bytes): batch.add(bytes)
                case .release(let held):
                    for frame in held { batch.add(frame) }
                }
            }
            let notify = !batch.injected.isEmpty
            queueToGuest(&state, batch.injected)
            return (batch, notify)
        }
    }

    enum Outcome {
        case pass
        case drop
        case replace([UInt8])
        // A hold's frames, let through in order.
        case release([[UInt8]])
    }

    // Stages in order, each with its own refusal reason (ADR-0153 point 3).
    private func decideFromGuest(
        _ frame: UnsafeRawBufferPointer, _ state: inout State, now: UInt64, injected: inout [[UInt8]]
    ) -> Outcome {
        guard let parsed = FrameParser.parse(frame), state.guardian != nil else { return .drop }
        let restricted = state.policy.mode != .open
        // In place: a copy would make the guard's learned sets copy themselves on every frame.
        if case .drop(let reason)? = state.guardian?.checkOrigin(frame, parsed) {
            refuse(&state, reason: reason, parsed: parsed)
            return .drop
        }
        guard let guardian = state.guardian else { return .drop }
        if let ip = parsed.ip, let stop = boundary(frame, ip, guardian, state.hosts) {
            if case .refused(let reason) = stop { refuse(&state, reason: reason, parsed: parsed) }
            return .drop
        }
        if restricted, case .drop(let reason) = guardian.checkDestination(frame, parsed) {
            refuse(&state, reason: reason, parsed: parsed)
            return .drop
        }
        guard let ip = parsed.ip else { return .pass }
        // MLD carries a hop-by-hop Router Alert (RFC 3810 5), the one option the link's own messages need.
        if ip.hasOnlyRouterAlert, guardian.isListenerMessage(ip) { return .pass }
        if restricted, ip.hasOptions || ip.isFragment {
            refuse(&state, reason: .notInspectable, parsed: parsed)
            return .drop
        }
        if guardian.staysOnLink(frame, parsed, ip, fromGuest: true) {
            state.guardian?.sentDHCP(frame, parsed, ip)
            return .pass
        }
        if parsed.destination.isGroup || guardian.isGroupAddress(ip.destination) {
            guard restricted else { return .pass }
            refuse(&state, reason: .link, parsed: parsed)
            return .drop
        }
        let gateway = gatewayAddress(state, ipv6: ip.source.isIPv6)
        let reachesBeyond = state.network?.mode != .hostOnly
        switch ip.transport {
        case .udp(let udp) where udp.destinationPort == 53:
            return dnsQuery(frame, parsed, ip, udp, gateway: gateway, &state, now: now, injected: &injected)
        case .tcp(let tcp)
        where tcp.destinationPort == 53 && reachesBeyond && (ip.destination == gateway || restricted):
            return divert(
                frame, parsed, ip, tcp, kind: .dns, rule: nil, name: nil, &state, now: now, injected: &injected)
        // The revocation list the leaf names, served by the worker itself (ADR-0160 point 6).
        case .tcp(let tcp)
        where tcp.destinationPort == CredentialRoutes.revocationPort && ip.destination == gateway
            && state.credentials != nil:
            return divert(
                frame, parsed, ip, tcp, kind: .revocation, rule: nil, name: nil, &state, now: now, injected: &injected)
        default:
            let outcome = flowFromGuest(frame, parsed, ip, &state, now: now, injected: &injected)
            return clamped(outcome, frame, parsed, ip, &state, now: now)
        }
    }

    enum Stop {
        case refused(EgressReason)
        // Without a record, as what guests send to IPv6 groups all the time.
        case dropped
    }

    // Every-mode stages: loopback, UDP to IPv6 multicast, ICMP errors (ADR-0153 points 4, 5, 18).
    private func boundary(
        _ frame: UnsafeRawBufferPointer, _ ip: IPHeader, _ guardian: LinkGuard, _ hosts: CompiledHosts
    )
        -> Stop?
    {
        if hosts.isNever(ip.destination) { return .refused(.loopback) }
        if ip.protocolNumber == IPProtocol.udp, ip.destination.isIPv6Multicast { return .dropped }
        guard FrameParser.isError(ip) else { return nil }
        if ip.isFragment { return .refused(.notInspectable) }
        guard let quoted = FrameParser.quotedAddresses(frame, ip) else { return .refused(.notInspectable) }
        guard guardian.isOwn(quoted.destination) else { return .refused(.spoofed) }
        return hosts.isNever(quoted.source) ? .refused(.loopback) : nil
    }

    private func flowFromGuest(
        _ frame: UnsafeRawBufferPointer, _ parsed: ParsedFrame, _ ip: IPHeader, _ state: inout State,
        now: UInt64, injected: inout [[UInt8]]
    ) -> Outcome {
        guard let key = Self.key(ip, fromGuest: true, linkPeer: parsed.destination, macMAC: state.guardian?.macMAC)
        else {
            if state.policy.mode == .open { return .pass }
            refuse(&state, reason: .notInspectable, parsed: parsed, frame: frame, now: now, injected: &injected)
            return .drop
        }
        if var flow = state.flows[key] {
            flow.lastSeen = now
            let outcome = continueFromGuest(frame, parsed, ip, key: key, &flow, &state, now: now, injected: &injected)
            state.flows[key] = flow
            if !(state.guardian?.isOnLink(ip.destination) ?? true), state.unansweredSince == nil {
                state.unansweredSince = now
            }
            return outcome
        }
        if case .tcp(let tcp) = ip.transport, !tcp.flags.contains(.syn) || tcp.flags.contains(.ack) {
            // A segment of a flow the filter does not know, as after a rebind: an open run passes it.
            if state.policy.mode == .open { return .pass }
            refuse(&state, reason: .noRule, parsed: parsed, frame: frame, now: now, injected: &injected)
            return .drop
        }
        if case .icmp(let icmp) = ip.transport, !isEchoRequest(icmp, ipv6: ip.source.isIPv6) {
            return state.policy.mode == .open ? .pass : .drop
        }
        let destination = state.hosts.classifyFrame(ip.destination, toMacMAC: key.remoteIsMac)
        let names = state.names.names(for: ip.destination, at: now)
        // HTTP/3 there would go past the proxy; port unreachable sends the client to TCP at once, in every mode.
        if case .udp(let udp) = ip.transport, credentialHost(port: udp.destinationPort, names: names, state) != nil {
            refuse(
                &state, reason: .credential, parsed: parsed, frame: frame, now: now, injected: &injected,
                unreachable: .port)
            return .drop
        }
        let verdict = state.policy.verdict(for: key, destination: destination, names: names)
        var flow = Flow(decision: .allowed, fromGuest: true, created: now, lastSeen: now)
        if case .tcp(let tcp) = ip.transport,
            let host = credentialHost(port: tcp.destinationPort, names: names, state)
        {
            switch verdict {
            case .refused: break
            case .address(let rule):
                return divert(
                    frame, parsed, ip, tcp, kind: .credential, rule: rule, name: nil, &state, now: now,
                    injected: &injected)
            case .name(let rule, _):
                return divert(
                    frame, parsed, ip, tcp, kind: .credential, rule: rule, name: host, &state, now: now,
                    injected: &injected)
            }
        }
        switch verdict {
        case .refused(let reason):
            refuse(&state, reason: reason, parsed: parsed, frame: frame, now: now, injected: &injected)
            return .drop
        case .address(let rule):
            flow.rule = rule
        case .name(let rule, let name):
            flow.rule = rule
            flow.name = name
            flow.nameSource = .dns
            if case .tcp(let tcp) = ip.transport, tcp.destinationPort == 80, state.network?.mode != .hostOnly {
                return divert(
                    frame, parsed, ip, tcp, kind: .http, rule: rule, name: name, &state, now: now, injected: &injected)
            }
            if case .tcp(let tcp) = ip.transport, tcp.destinationPort == 443 {
                flow.decision = .held
                flow.hold = TLSHold(start: tcp.sequence &+ 1, since: now)
                flow.guestNext = tcp.sequence &+ 1
                guard state.flows.insert(flow, for: key) else {
                    refuse(&state, reason: .limit, parsed: parsed, frame: frame, now: now, injected: &injected)
                    return .drop
                }
                // A SYN's data and Fast Open option are taken off; the client sends the data again (RFC 7413).
                if tcp.hasFastOpen || ip.payloadLength > 0 {
                    return .replace(Self.withoutFastOpen(frame, ip, tcp))
                }
                return .pass
            }
        }
        if case .tcp(let tcp) = ip.transport { flow.guestNext = tcp.sequence &+ 1 }
        guard state.flows.insert(flow, for: key) else {
            refuse(&state, reason: .limit, parsed: parsed, frame: frame, now: now, injected: &injected)
            return .drop
        }
        state.allowed += 1
        state.pending.append(connectionRecord(key, flow, decision: .allowed, reason: verdict.reason))
        if !(state.guardian?.isOnLink(ip.destination) ?? true), state.unansweredSince == nil {
            state.unansweredSince = now
        }
        return .pass
    }

    private func continueFromGuest(
        _ frame: UnsafeRawBufferPointer, _ parsed: ParsedFrame, _ ip: IPHeader, key: FlowKey, _ flow: inout Flow,
        _ state: inout State, now: UInt64, injected: inout [[UInt8]]
    ) -> Outcome {
        flow.bytesOut &+= UInt64(ip.payloadLength)
        switch flow.decision {
        case .refused(let reason):
            refuse(&state, reason: reason, parsed: parsed, frame: frame, now: now, injected: &injected, record: false)
            return .drop
        case .diverted(let listenerPort):
            track(&flow, ip, fromGuest: true)
            return rewriteToListener(frame, ip, listenerPort: listenerPort, state)
        case .allowed:
            track(&flow, ip, fromGuest: true)
            // Held bytes stay until acknowledged: a retransmission over them must carry them.
            if let hold = flow.hold, case .tcp(let tcp) = ip.transport, ip.payloadLength > 0 {
                let data = UnsafeRawBufferPointer(
                    rebasing: frame[ip.payloadOffset..<(ip.payloadOffset + ip.payloadLength)])
                if !hold.matches(data, at: tcp.sequence) { return .drop }
            }
            return .pass
        case .held:
            guard case .tcp(let tcp) = ip.transport else { return .drop }
            if tcp.flags.contains(.rst) || tcp.flags.contains(.fin) {
                flow.decision = .refused(.noServerName)
                return .pass
            }
            guard ip.payloadLength > 0, var hold = flow.hold else { return .pass }
            let data = UnsafeRawBufferPointer(rebasing: frame[ip.payloadOffset..<(ip.payloadOffset + ip.payloadLength)])
            let before = hold.stored
            switch hold.take(data, at: tcp.sequence, frame: frame) {
            case .repeated:
                return .drop
            case .conflicting, .tooLarge:
                flow.hold = hold
                return endHeld(
                    key, &flow, reason: .notInspectable, &state, now: now, injected: &injected, parsed: parsed)
            case .added:
                break
            }
            // The flow in the table still counts its hold as it was.
            let totals = state.flows.holds
            guard totals.count <= FlowTable.holdLimit, totals.bytes - before + hold.stored <= FlowTable.holdBytes else {
                flow.hold = hold
                return endHeld(key, &flow, reason: .limit, &state, now: now, injected: &injected, parsed: parsed)
            }
            flow.hold = hold
            switch TLSClientHello.read(hold.bytes) {
            case .needMore:
                return .drop
            case .notHello:
                return endHeld(
                    key, &flow, reason: .notInspectable, &state, now: now, injected: &injected, parsed: parsed)
            case .hello(nil, _):
                return endHeld(key, &flow, reason: .noServerName, &state, now: now, injected: &injected, parsed: parsed)
            case .hello(let serverName?, _):
                guard let name = try? DomainName(serverName),
                    let rule = state.policy.allowsName(name, transport: .tcp, port: 443)
                else {
                    return endHeld(
                        key, &flow, reason: .nameMismatch, &state, now: now, injected: &injected, parsed: parsed)
                }
                flow.name = name
                flow.nameSource = .serverName
                flow.rule = rule
                if state.names.holds(name, at: key.remote, now: now) {
                    return releaseHeld(key, &flow, &state)
                }
                // Resolved off the pump; the flow stays held meanwhile, and its retransmissions wait.
                resolveHeld(key, name: name, reachesBeyond: state.network?.mode != .hostOnly)
                return .drop
            }
        }
    }

    private func releaseHeld(_ key: FlowKey, _ flow: inout Flow, _ state: inout State) -> Outcome {
        flow.decision = .allowed
        // Until now the server had nothing past the SYN, where a RST to it belongs (RFC 5961 3.2).
        if let hold = flow.hold { flow.guestNext = hold.end }
        state.allowed += 1
        state.pending.append(connectionRecord(key, flow, decision: .allowed, reason: .rule))
        return .release(flow.hold?.frames ?? [])
    }

    private func endHeld(
        _ key: FlowKey, _ flow: inout Flow, reason: EgressReason, _ state: inout State, now: UInt64,
        injected: inout [[UInt8]], parsed: ParsedFrame
    ) -> Outcome {
        flow.decision = .refused(reason)
        state.refused += 1
        state.pending.append(connectionRecord(key, flow, decision: .refused, reason: reason))
        if let resets = resets(of: key, flow, guardian: state.guardian, macs: (parsed.source, parsed.destination)) {
            if allowReply(&state, now: now) { injected.append(resets.toGuest) }
            return .replace(resets.toRemote)
        }
        return .drop
    }

    // The worker's own lookup of a server name the forwarder did not answer for the flow's address; a host-only
    // network has nothing the Mac's resolver would name.
    private func resolveHeld(_ key: FlowKey, name: DomainName, reachesBeyond: Bool) {
        guard reachesBeyond else {
            return queue.async { self.heldResolved(key, name: name, .noSuchRecord) }
        }
        let type = key.remote.isIPv6 ? DNSMessage.RecordType.aaaa : DNSMessage.RecordType.a
        resolver.resolve(.name(name), type: type) { [weak self] resolution in
            guard let self else { return }
            self.queue.async { self.heldResolved(key, name: name, resolution) }
        }
    }

    private func heldResolved(_ key: FlowKey, name: DomainName, _ resolution: NameResolution) {
        let now = clock()
        var toRemote: [[UInt8]] = []
        let (port, notify) = state.withLock { state -> (Port?, Bool) in
            guard !state.stopped else { return (nil, false) }
            if case .records(let records) = resolution {
                state.names.bind(
                    name, to: DNSForwarder.addresses(of: name, in: records, policy: state.policy, hosts: state.hosts),
                    at: now)
            }
            guard var flow = state.flows[key], flow.decision == .held else { return (nil, false) }
            var injected: [[UInt8]] = []
            if state.names.holds(name, at: key.remote, now: now) {
                flow.decision = .allowed
                if let hold = flow.hold { flow.guestNext = hold.end }
                state.allowed += 1
                state.pending.append(connectionRecord(key, flow, decision: .allowed, reason: .rule))
                toRemote = flow.hold?.frames ?? []
            } else {
                flow.decision = .refused(.addressMismatch)
                state.refused += 1
                state.pending.append(
                    connectionRecord(key, flow, decision: .refused, reason: .addressMismatch))
                if let resets = resets(of: key, flow, guardian: state.guardian) {
                    toRemote = [resets.toRemote]
                    if allowReply(&state, now: now) { injected.append(resets.toGuest) }
                }
            }
            state.flows[key] = flow
            queueToGuest(&state, injected)
            return (state.port.port, !injected.isEmpty)
        }
        port?.writeUpstream(toRemote)
        if notify { port?.notifyReadable() }
    }

    // MARK: - DNS

    private func dnsQuery(
        _ frame: UnsafeRawBufferPointer, _ parsed: ParsedFrame, _ ip: IPHeader, _ udp: UDPHeader,
        gateway: HostAddress?, _ state: inout State, now: UInt64, injected: inout [[UInt8]]
    ) -> Outcome {
        let payload = Array(frame[ip.payloadOffset..<(ip.payloadOffset + ip.payloadLength)])
        let action = state.forwarder.query(
            payload, from: ip.source, port: udp.sourcePort, to: ip.destination, gateway: gateway,
            policy: state.policy, macs: (parsed.source, parsed.destination), now: now, records: &state.pending,
            machine: machine, resolves: state.network?.mode != .hostOnly, routed: state.credentials?.hosts ?? [])
        switch action {
        case .pass:
            return flowFromGuest(frame, parsed, ip, &state, now: now, injected: &injected)
        case .forward(let server, let changed):
            if server == ip.destination, changed == nil { return .pass }
            return .replace(
                ReplyFrames.udp(
                    source: parsed.source, destination: parsed.destination, from: ip.source, port: udp.sourcePort,
                    to: server, port: 53, payload: changed ?? payload))
        case .answer(let answer):
            injected.append(
                ReplyFrames.udp(
                    source: parsed.destination, destination: parsed.source, from: ip.destination, port: 53,
                    to: ip.source, port: udp.sourcePort, payload: answer))
            return .drop
        case .resolve(let query):
            resolveQuery(
                query, guest: ip.source, guestPort: udp.sourcePort, server: ip.destination,
                macs: (parsed.source, parsed.destination), reachesBeyond: state.network?.mode != .hostOnly)
            return .drop
        }
    }

    // A query the Mac's resolver answers, `reduced`: the proxy did not answer, or the query is IPv6's. Its start was
    // counted against the forwarder's budget, and its end is here. A host-only network gets SERVFAIL instead.
    private func resolveQuery(
        _ query: DNSMessage, guest: HostAddress, guestPort: UInt16, server: HostAddress,
        macs: (guest: MAC, server: MAC),
        reachesBeyond: Bool
    ) {
        guard let asked = DNSForwarder.asked(in: query), reachesBeyond else {
            return queue.async {
                self.answerQuery(query, .failed, guest: guest, guestPort: guestPort, server: server, macs: macs)
            }
        }
        resolver.resolve(asked, type: query.questions[0].type) { [weak self] resolution in
            guard let self else { return }
            self.queue.async {
                self.answerQuery(query, resolution, guest: guest, guestPort: guestPort, server: server, macs: macs)
            }
        }
    }

    private func answerQuery(
        _ query: DNSMessage, _ resolution: NameResolution, guest: HostAddress, guestPort: UInt16, server: HostAddress,
        macs: (guest: MAC, server: MAC)
    ) {
        let now = clock()
        let port = state.withLock { state -> Port? in
            guard !state.stopped else { return nil }
            state.forwarder.endResolving()
            let answer = DNSForwarder.answer(
                query, from: resolution, policy: state.policy, hosts: state.hosts, names: &state.names, now: now,
                records: &state.pending, machine: machine, limit: DNSForwarder.size(offeredBy: query))
            queueToGuest(
                &state,
                [
                    ReplyFrames.udp(
                        source: macs.server, destination: macs.guest, from: server, port: 53, to: guest,
                        port: guestPort, payload: answer)
                ])
            return state.port.port
        }
        port?.notifyReadable()
    }

    // A DNS message over TCP from the divert's listener: answered here, or through the Mac's resolver in allowlist
    // and open, since the proxy closes TCP.
    func answerStream(_ message: [UInt8], answer: @escaping @Sendable ([UInt8]) -> Void) {
        answerMessage(message, overTCP: true) { bytes in
            if let bytes { answer(bytes) }
        }
    }

    // A query the guest's agent sent on from a program in the guest (ADR-0015, amended): answered as a query over
    // TCP is, by the policy, here or through the Mac's resolver, within the size its transport takes. A stopped
    // filter answers SERVFAIL.
    public func answerGuestDNS(_ message: [UInt8], overTCP: Bool) async -> [UInt8] {
        await withCheckedContinuation { continuation in
            answerMessage(message, overTCP: overTCP) { bytes in
                continuation.resume(returning: bytes ?? Self.serverFailure(to: message, overTCP: overTCP))
            }
        }
    }

    static func serverFailure(to message: [UInt8], overTCP: Bool) -> [UInt8] {
        guard let query = try? DNSMessage.parse(message), !query.isResponse else {
            return DNSMessage.failure(id: DNSMessage.id(of: message) ?? 0, code: DNSMessage.ResponseCode.serverFailure)
        }
        return DNSMessage.answer(to: query, code: DNSMessage.ResponseCode.serverFailure)
            .encoded(limit: answerLimit(of: query, overTCP: overTCP))
    }

    static func answerLimit(of query: DNSMessage, overTCP: Bool) -> Int {
        overTCP ? 65535 : DNSForwarder.size(offeredBy: query)
    }

    // `answer` gets the bytes once, or nil once the filter has stopped.
    private func answerMessage(
        _ message: [UInt8], overTCP: Bool, answer: @escaping @Sendable ([UInt8]?) -> Void
    ) {
        let now = clock()
        let local = state.withLock { state -> (DNSMessage?, [UInt8]?) in
            guard !state.stopped else { return (nil, nil) }
            guard let query = try? DNSMessage.parse(message), !query.isResponse else {
                return (nil, DNSMessage.failure(id: DNSMessage.id(of: message) ?? 0, code: 1))
            }
            let limit = Self.answerLimit(of: query, overTCP: overTCP)
            guard query.opcode == 0, let asked = DNSForwarder.asked(in: query) else {
                return (nil, DNSMessage.answer(to: query, code: query.opcode == 0 ? 1 : 4).encoded(limit: limit))
            }
            if case .name(let name) = asked, let local = DNSForwarder.local(query, name: name) {
                return (nil, local.answer.encoded(limit: limit))
            }
            switch asked.answer(under: state.policy) {
            case .refused:
                state.pending.append(
                    .dns(
                        asked.text, type: DNSForwarder.typeName(query.questions[0].type), decision: .refused,
                        reason: state.policy.mode == .blocked ? .blockedMode : .noRule, machine: machine))
                return (nil, DNSMessage.answer(to: query, code: 3, extendedError: 15).encoded(limit: limit))
            case .noData:
                return (nil, DNSMessage.answer(to: query, code: 0).encoded(limit: limit))
            case .allowed:
                let type = query.questions[0].type
                if DNSForwarder.withholdsBinding(
                    type, of: asked, policy: state.policy, routed: state.credentials?.hosts ?? [])
                {
                    return (nil, DNSMessage.answer(to: query, code: 0).encoded(limit: limit))
                }
                // The same budget as queries over UDP: past it, SERVFAIL.
                guard state.network?.mode != .hostOnly, state.forwarder.startResolving(at: now) else {
                    state.pending.append(
                        .dns(
                            asked.text, type: DNSForwarder.typeName(type), decision: .refused, reason: .limit,
                            machine: machine))
                    return (
                        nil,
                        DNSMessage.answer(to: query, code: DNSMessage.ResponseCode.serverFailure).encoded(limit: limit)
                    )
                }
                return (query, nil)
            }
        }
        if let bytes = local.1 { return answer(bytes) }
        guard let query = local.0, let asked = DNSForwarder.asked(in: query) else { return answer(nil) }
        let limit = Self.answerLimit(of: query, overTCP: overTCP)
        resolver.resolve(asked, type: query.questions[0].type) { [weak self] resolution in
            guard let self else { return answer(nil) }
            let bytes = self.state.withLock { state -> [UInt8]? in
                guard !state.stopped else { return nil }
                state.forwarder.endResolving()
                return DNSForwarder.answer(
                    query, from: resolution, policy: state.policy, hosts: state.hosts, names: &state.names, now: now,
                    records: &state.pending, machine: self.machine, limit: limit)
            }
            answer(bytes)
        }
    }

    // MARK: - Diverts

    private func divert(
        _ frame: UnsafeRawBufferPointer, _ parsed: ParsedFrame, _ ip: IPHeader, _ tcp: TCPHeader, kind: DivertKind,
        rule: String?, name: DomainName?, _ state: inout State, now: UInt64, injected: inout [[UInt8]]
    ) -> Outcome {
        let key = Self.key(ip, fromGuest: true, linkPeer: parsed.destination, macMAC: state.guardian?.macMAC)
        if let key, var flow = state.flows[key] {
            flow.lastSeen = now
            let outcome = continueFromGuest(frame, parsed, ip, key: key, &flow, &state, now: now, injected: &injected)
            state.flows[key] = flow
            return outcome
        }
        guard let key, tcp.flags.contains(.syn), !tcp.flags.contains(.ack) else {
            refuse(&state, reason: .noRule, parsed: parsed, frame: frame, now: now, injected: &injected)
            return .drop
        }
        guard let listenerPort = state.listenerPorts[ip.source.isIPv6],
            gatewayAddress(state, ipv6: ip.source.isIPv6) != nil
        else {
            // The listener is not ready, or the Mac has no address of the family: the guest tries again.
            refuse(&state, reason: .limit, parsed: parsed, frame: frame, now: now, injected: &injected)
            return .drop
        }
        var flow = Flow(decision: .diverted(listenerPort: listenerPort), fromGuest: true, created: now, lastSeen: now)
        flow.rule = rule
        flow.name = name
        flow.guestNext = tcp.sequence &+ 1
        guard state.flows.insert(flow, for: key) else {
            refuse(&state, reason: .limit, parsed: parsed, frame: frame, now: now, injected: &injected)
            return .drop
        }
        state.diverts[DivertKey(guest: ip.source, port: tcp.sourcePort)] = DivertEntry(
            remote: ip.destination, remotePort: tcp.destinationPort, kind: kind, rule: rule, name: name,
            remoteIsMac: key.remoteIsMac)
        return rewriteToListener(frame, ip, listenerPort: listenerPort, state)
    }

    private func rewriteToListener(
        _ frame: UnsafeRawBufferPointer, _ ip: IPHeader, listenerPort: UInt16, _ state: State
    )
        -> Outcome
    {
        guard let listener = gatewayAddress(state, ipv6: ip.source.isIPv6) else { return .drop }
        var bytes = Array(frame)
        bytes.withUnsafeMutableBytes { buffer in
            buffer.store(listener, at: ip.offset + (ip.source.isIPv6 ? 24 : 16))
            buffer.store(listenerPort, at: ip.transportOffset + 2)
            Checksum.complete(buffer, Self.moved(ip, destination: listener))
        }
        return .replace(bytes)
    }

    func listenerReady(port: UInt16, ipv6: Bool, generation: Int) {
        state.withLock { state in
            guard state.generation == generation else { return }
            state.listenerPorts[ipv6] = port
        }
    }

    var generation: Int { state.withLock { $0.generation } }

    // Where a connection the listener accepted was going, while its flow is diverted.
    func divertEntry(guest: HostAddress, port: UInt16) -> DivertEntry? {
        state.withLock { $0.diverts[DivertKey(guest: guest, port: port)] }
    }

    // A request on a diverted port-80 connection: its origin must be allowed for 80 and resolve, by the worker, to
    // the address the guest connected to.
    func checkRequest(
        origin: String, entry: DivertEntry, guest: HostAddress, port: UInt16, answer: @escaping @Sendable (Bool) -> Void
    ) {
        let now = clock()
        guard let name = try? DomainName(origin) else {
            state.withLock { state in
                recordRequest(origin, entry, guest: guest, port: port, allowed: false, reason: .nameMismatch, &state)
            }
            return answer(false)
        }
        let decided = state.withLock { state -> Bool? in
            guard !state.stopped else { return false }
            let decided: Bool?
            if state.policy.allowsName(name, transport: .tcp, port: 80) == nil
                || !(entry.remote.domain.isGloballyReachable || state.policy.keepsPrivate(entry.remote))
            {
                decided = false
            } else {
                decided = state.names.holds(name, at: entry.remote, now: now) ? true : nil
            }
            if let decided {
                recordRequest(
                    origin, entry, guest: guest, port: port, allowed: decided, reason: decided ? .rule : .nameMismatch,
                    &state)
            }
            return decided
        }
        if let decided { return answer(decided) }
        let type = entry.remote.isIPv6 ? DNSMessage.RecordType.aaaa : DNSMessage.RecordType.a
        resolver.resolve(.name(name), type: type) { [weak self] resolution in
            guard let self else { return answer(false) }
            let now = self.clock()
            let holds = self.state.withLock { state -> Bool in
                guard !state.stopped else { return false }
                if case .records(let records) = resolution {
                    state.names.bind(
                        name,
                        to: DNSForwarder.addresses(of: name, in: records, policy: state.policy, hosts: state.hosts),
                        at: now)
                }
                let holds = state.names.holds(name, at: entry.remote, now: now)
                self.recordRequest(
                    origin, entry, guest: guest, port: port, allowed: holds, reason: holds ? .rule : .addressMismatch,
                    &state)
                return holds
            }
            answer(holds)
        }
    }

    // Another name than a route's on a credential flow: one a name rule allowed is checked as a held hello on 443
    // would be, allowed for the port and resolved by the worker to the address; one an address rule allowed passes.
    func checkHello(
        _ serverName: String?, entry: DivertEntry, guest: HostAddress, port: UInt16,
        answer: @escaping @Sendable (Bool) -> Void
    ) {
        guard entry.name != nil, entry.remotePort == 443 else {
            state.withLock { state in
                recordHello(serverName, entry: entry, guest: guest, port: port, allowed: true, reason: .rule, &state)
            }
            return answer(true)
        }
        guard let serverName, let name = try? DomainName(serverName) else {
            recordHello(
                serverName, entry: entry, guest: guest, port: port, allowed: false,
                reason: serverName == nil ? .noServerName : .nameMismatch)
            return answer(false)
        }
        let now = clock()
        let decided = state.withLock { state -> Bool? in
            guard !state.stopped else { return false }
            let decided: Bool?
            if state.policy.allowsName(name, transport: .tcp, port: entry.remotePort) == nil {
                decided = false
            } else {
                decided = state.names.holds(name, at: entry.remote, now: now) ? true : nil
            }
            if let decided {
                recordHello(
                    serverName, entry: entry, guest: guest, port: port, allowed: decided,
                    reason: decided ? .rule : .nameMismatch, &state)
            }
            return decided
        }
        if let decided { return answer(decided) }
        let type = entry.remote.isIPv6 ? DNSMessage.RecordType.aaaa : DNSMessage.RecordType.a
        resolver.resolve(.name(name), type: type) { [weak self] resolution in
            guard let self else { return answer(false) }
            let now = self.clock()
            let holds = self.state.withLock { state -> Bool in
                guard !state.stopped else { return false }
                if case .records(let records) = resolution {
                    state.names.bind(
                        name,
                        to: DNSForwarder.addresses(of: name, in: records, policy: state.policy, hosts: state.hosts),
                        at: now)
                }
                let holds = state.names.holds(name, at: entry.remote, now: now)
                self.recordHello(
                    serverName, entry: entry, guest: guest, port: port, allowed: holds,
                    reason: holds ? .rule : .addressMismatch, &state)
                return holds
            }
            answer(holds)
        }
    }

    func recordHello(
        _ serverName: String?, entry: DivertEntry, guest: HostAddress, port: UInt16, allowed: Bool,
        reason: EgressReason
    ) {
        state.withLock { state in
            recordHello(serverName, entry: entry, guest: guest, port: port, allowed: allowed, reason: reason, &state)
        }
    }

    private func recordHello(
        _ serverName: String?, entry: DivertEntry, guest: HostAddress, port: UInt16, allowed: Bool,
        reason: EgressReason, _ state: inout State
    ) {
        guard !state.stopped else { return }
        if allowed { state.allowed += 1 } else { state.refused += 1 }
        state.pending.append(
            .connection(
                transport: "tcp", source: "\(guest):\(port)", address: entry.remote.description,
                port: entry.remotePort, name: serverName, nameSource: serverName == nil ? nil : .serverName,
                decision: allowed ? .allowed : .refused, reason: reason, rule: entry.rule, machine: machine))
    }

    // In the decision's hold of the state, so that a stop finds both or neither.
    private func recordRequest(
        _ origin: String, _ entry: DivertEntry, guest: HostAddress, port: UInt16, allowed: Bool, reason: EgressReason,
        _ state: inout State
    ) {
        guard !state.stopped else { return }
        if allowed { state.allowed += 1 } else { state.refused += 1 }
        state.pending.append(
            .connection(
                transport: "tcp", source: "\(guest):\(port)", address: entry.remote.description,
                port: entry.remotePort, name: origin, nameSource: .request, decision: allowed ? .allowed : .refused,
                reason: reason, rule: entry.rule, machine: machine))
    }

    // MARK: - Frames from the network

    func fromNetwork(_ buffers: [UnsafeMutableRawBufferPointer], lengths: [Int], generation: Int) -> [Int] {
        let now = clock()
        return state.withLock { state in
            guard state.generation == generation, !state.stopped else { return [] }
            var kept: [Int] = []
            for (index, length) in lengths.enumerated() {
                let result = decideFromNetwork(buffers[index], length: length, &state, now: now)
                guard let newLength = result else { continue }
                if kept.count != index {
                    let target = buffers[kept.count]
                    target.copyMemory(from: UnsafeRawBufferPointer(rebasing: buffers[index][0..<newLength]))
                }
                kept.append(newLength)
            }
            return kept
        }
    }

    // The frame's length once let through, or nil. `buffer` is the whole read buffer, which a rewritten answer may
    // fill past the frame it replaces.
    private func decideFromNetwork(
        _ buffer: UnsafeMutableRawBufferPointer, length: Int, _ state: inout State, now: UInt64
    ) -> Int? {
        let frame = UnsafeMutableRawBufferPointer(rebasing: buffer[0..<length])
        let bytes = UnsafeRawBufferPointer(frame)
        guard let parsed = FrameParser.parse(bytes), var guardian = state.guardian else { return nil }
        let policy = state.policy
        guardian.learn(bytes, parsed, allowsPeer: policy.allowsPeer)
        state.guardian = guardian
        if case .drop(let reason) = guardian.fromNetwork(parsed) {
            refuse(&state, reason: reason, parsed: parsed)
            return nil
        }
        guard let ip = parsed.ip else { return frame.count }
        if parsed.destination.isGroup || guardian.staysOnLink(bytes, parsed, ip, fromGuest: false) {
            return frame.count
        }
        if !guardian.isOnLink(ip.source) { state.unansweredSince = nil }
        if case .udp(let udp) = ip.transport, udp.sourcePort == 53,
            state.forwarder.pending[
                DNSForwarder.PendingKey(
                    guest: ip.destination, guestPort: udp.destinationPort,
                    id: DNSMessage.id(of: bytes[ip.payloadOffset..<(ip.payloadOffset + ip.payloadLength)]) ?? 0)] != nil
        {
            let payload = Array(bytes[ip.payloadOffset..<(ip.payloadOffset + ip.payloadLength)])
            switch state.forwarder.reply(
                payload, from: ip.source, to: ip.destination, port: udp.destinationPort, policy: state.policy,
                hosts: state.hosts, names: &state.names, now: now, records: &state.pending, machine: machine)
            {
            case .pass:
                return frame.count
            case .drop:
                return nil
            case .replace(let answer, let server):
                let reply = ReplyFrames.udp(
                    source: parsed.source, destination: parsed.destination, from: server, port: 53, to: ip.destination,
                    port: udp.destinationPort, payload: answer)
                guard reply.count <= buffer.count else { return nil }
                reply.withUnsafeBytes { buffer.copyMemory(from: $0) }
                return reply.count
            }
        }
        // A reply from a divert's listener goes back as from where the guest connected.
        if case .tcp(let tcp) = ip.transport, ip.source == gatewayAddress(state, ipv6: ip.source.isIPv6),
            tcp.sourcePort == state.listenerPorts[ip.source.isIPv6],
            let entry = state.diverts[DivertKey(guest: ip.destination, port: tcp.destinationPort)]
        {
            frame.store(entry.remote, at: ip.offset + (ip.source.isIPv6 ? 8 : 12))
            frame.store(entry.remotePort, at: ip.transportOffset)
            Checksum.complete(frame, Self.moved(ip, source: entry.remote))
            let key = FlowKey(
                protocolNumber: IPProtocol.tcp, guest: ip.destination, guestPort: tcp.destinationPort,
                remote: entry.remote, remotePort: entry.remotePort, remoteIsMac: entry.remoteIsMac)
            if var flow = state.flows[key] {
                flow.lastSeen = now
                track(&flow, ip, fromGuest: false)
                state.flows[key] = flow
            }
            return frame.count
        }
        guard let key = Self.key(ip, fromGuest: false, linkPeer: parsed.source, macMAC: guardian.macMAC) else {
            if state.policy.mode == .open { return frame.count }
            // An error about an allowed flow, as Packet Too Big, which path MTU discovery needs (RFC 4890 4.3.1).
            guard let quoted = FrameParser.quotedFlow(bytes, ip, linkPeer: parsed.source, macMAC: guardian.macMAC),
                quoted.guest == ip.destination,
                let flow = state.flows[quoted], flow.decision == .allowed || flow.decision == .held
            else { return nil }
            return frame.count
        }
        if var flow = state.flows[key] {
            flow.lastSeen = now
            flow.bytesIn &+= UInt64(ip.payloadLength)
            track(&flow, ip, fromGuest: false)
            if case .tcp(let tcp) = ip.transport, let hold = flow.hold, flow.decision == .allowed,
                tcp.flags.contains(.ack), Int32(bitPattern: tcp.acknowledgment &- hold.end) >= 0
            {
                flow.hold = nil
            }
            state.flows[key] = flow
            if case .refused = flow.decision { return nil }
            return clampFromNetwork(frame, ip, key: key, &state, now: now)
        }
        // Something the other end opens: the Mac in every mode, peers with a rule.
        let fromMac =
            ip.source == gatewayAddress(state, ipv6: ip.source.isIPv6)
            && (guardian.macMAC == nil || parsed.source == guardian.macMAC)
        let opens: Bool
        switch ip.transport {
        case .tcp(let tcp): opens = tcp.flags.contains(.syn) && !tcp.flags.contains(.ack)
        case .icmp(let icmp): opens = isEchoRequest(icmp, ipv6: ip.source.isIPv6)
        default: opens = true
        }
        guard opens else {
            return state.policy.mode == .open ? clampFromNetwork(frame, ip, key: nil, &state, now: now) : nil
        }
        let allowed =
            fromMac || state.policy.mode == .open
            || (guardian.isOnLink(ip.source) && state.policy.allowsPeer(ip.source))
        guard allowed else {
            refuse(&state, reason: .noRule, parsed: parsed)
            return nil
        }
        var flow = Flow(decision: .allowed, fromGuest: false, rule: fromMac ? "host" : nil, created: now, lastSeen: now)
        if case .tcp(let tcp) = ip.transport { flow.remoteNext = tcp.sequence &+ 1 }
        _ = state.flows.insert(flow, for: key)
        return clampFromNetwork(frame, ip, key: key, &state, now: now)
    }

    // MARK: - Segment size

    // A SYN that waits for the MTU of the Mac's route toward its remote.
    struct AwaitingRoute {
        var frame: [UInt8]
        var guest: HostAddress
        var remote: HostAddress
        // Nil for a segment an open run passes without a flow.
        var key: FlowKey?
        var toGuest: Bool
        var since: UInt64
    }

    private enum Clamp {
        case unchanged
        case changed
        case waits
    }

    // The frame the filter wrote is read again, since a divert's goes to the Mac.
    private func clamped(
        _ outcome: Outcome, _ frame: UnsafeRawBufferPointer, _ parsed: ParsedFrame, _ ip: IPHeader,
        _ state: inout State, now: UInt64
    ) -> Outcome {
        guard case .tcp(let tcp) = ip.transport, tcp.flags.contains(.syn) else { return outcome }
        var bytes: [UInt8]
        switch outcome {
        case .pass: bytes = Array(frame)
        case .replace(let written): bytes = written
        case .drop, .release: return outcome
        }
        let result = bytes.withUnsafeMutableBytes { buffer -> Clamp in
            guard let written = FrameParser.parse(UnsafeRawBufferPointer(buffer))?.ip else { return .unchanged }
            return clamp(buffer, written, toGuest: false, state)
        }
        switch result {
        case .unchanged:
            return outcome
        case .changed:
            return .replace(bytes)
        case .waits:
            let key = Self.key(ip, fromGuest: true, linkPeer: parsed.destination, macMAC: state.guardian?.macMAC)
            awaitRoute(bytes, ip, toGuest: false, key: key, &state, now: now)
            return .drop
        }
    }

    // The frame's length, or nil while it waits for the route.
    private func clampFromNetwork(
        _ frame: UnsafeMutableRawBufferPointer, _ ip: IPHeader, key: FlowKey?, _ state: inout State, now: UInt64
    ) -> Int? {
        guard case .waits = clamp(frame, ip, toGuest: true, state) else { return frame.count }
        awaitRoute(Array(frame), ip, toGuest: true, key: key, &state, now: now)
        return nil
    }

    // The guest's link and the Mac are reached without the Mac's route.
    private func clamp(_ frame: UnsafeMutableRawBufferPointer, _ ip: IPHeader, toGuest: Bool, _ state: State) -> Clamp {
        let remote = toGuest ? ip.source : ip.destination
        guard !SegmentSize.options(UnsafeRawBufferPointer(frame), ip).isEmpty, let guardian = state.guardian,
            !guardian.isOnLink(remote), state.hosts.classify(remote) == .elsewhere
        else { return .unchanged }
        guard let route = routeMTU.known(toward: remote.domain) else { return .waits }
        guard case .mtu(let mtu) = route, let limit = SegmentSize.largest(mtu: mtu, ipv6: remote.isIPv6) else {
            return .unchanged
        }
        return SegmentSize.clamp(frame, ip, to: limit) ? .changed : .unchanged
    }

    // Past the bound, or sent again while it waits, a SYN is dropped and its sender tries again.
    private func awaitRoute(
        _ frame: [UInt8], _ ip: IPHeader, toGuest: Bool, key: FlowKey?, _ state: inout State, now: UInt64
    ) {
        let key = key.flatMap { state.flows[$0] != nil ? $0 : nil }
        guard state.awaitingRoute.count < limits.awaitingRoute,
            key == nil || !state.awaitingRoute.contains(where: { $0.key == key && $0.toGuest == toGuest })
        else { return }
        let remote = toGuest ? ip.source : ip.destination
        state.awaitingRoute.append(
            AwaitingRoute(
                frame: frame, guest: toGuest ? ip.destination : ip.source, remote: remote, key: key, toGuest: toGuest,
                since: now))
        guard state.lookingUp[remote] == nil else { return }
        state.lookingUp[remote] = now
        queue.async { [weak self] in
            guard let self else { return }
            self.routeMTU.lookUp(toward: remote.domain) { [weak self] route in
                guard let self else { return }
                self.queue.async { self.routeFound(remote, route) }
            }
        }
    }

    private func routeFound(_ remote: HostAddress, _ route: RouteMTU) {
        let (port, toRemote, notify) = state.withLock { state -> (Port?, [[UInt8]], Bool) in
            state.lookingUp[remote] = nil
            guard !state.stopped else { return (nil, [], false) }
            let released = releaseAwaiting(&state, route: route) { $0.remote == remote }
            queueToGuest(&state, released.toGuest)
            return (state.port.port, released.toRemote, !released.toGuest.isEmpty)
        }
        port?.writeUpstream(toRemote)
        if notify { port?.notifyReadable() }
    }

    // Without a route, as past the wait, a SYN goes as it came.
    private func releaseAwaiting(
        _ state: inout State, route: RouteMTU?, where matches: (AwaitingRoute) -> Bool
    ) -> (toRemote: [[UInt8]], toGuest: [[UInt8]]) {
        var released: (toRemote: [[UInt8]], toGuest: [[UInt8]]) = ([], [])
        var left: [AwaitingRoute] = []
        for var waiting in state.awaitingRoute {
            guard matches(waiting) else {
                left.append(waiting)
                continue
            }
            guard stillPasses(waiting, state) else { continue }
            if case .mtu(let mtu)? = route, let limit = SegmentSize.largest(mtu: mtu, ipv6: waiting.remote.isIPv6) {
                waiting.frame.withUnsafeMutableBytes { buffer in
                    guard let ip = FrameParser.parse(UnsafeRawBufferPointer(buffer))?.ip else { return }
                    SegmentSize.clamp(buffer, ip, to: limit)
                }
            }
            if waiting.toGuest {
                released.toGuest.append(waiting.frame)
            } else {
                released.toRemote.append(waiting.frame)
            }
        }
        state.awaitingRoute = left
        return released
    }

    // A policy, host address or lease change while the SYN waited holds as for any frame.
    private func stillPasses(_ waiting: AwaitingRoute, _ state: State) -> Bool {
        guard let guardian = state.guardian, waiting.toGuest || guardian.isOwn(waiting.guest),
            !state.hosts.isNever(waiting.remote)
        else { return false }
        guard let key = waiting.key else { return state.policy.mode == .open }
        guard let flow = state.flows[key] else { return false }
        return flow.decision == .allowed || flow.decision == .held
    }

    // MARK: - Refusals and records

    // A drop without an answer: link-layer checks, and what comes from the network.
    private func refuse(_ state: inout State, reason: EgressReason, parsed: ParsedFrame) {
        state.refused += 1
        noteRefusal(&state, reason: reason, parsed: parsed)
    }

    // A refused flow answered fast: a RST to TCP, an ICMP unreachable to the rest, at most 100 a second.
    private func refuse(
        _ state: inout State, reason: EgressReason, parsed: ParsedFrame, frame: UnsafeRawBufferPointer, now: UInt64,
        injected: inout [[UInt8]], record: Bool = true, unreachable: ReplyFrames.Unreachable = .prohibited
    ) {
        if record {
            refuse(&state, reason: reason, parsed: parsed)
        }
        guard allowReply(&state, now: now) else { return }
        let reply =
            parsed.tcp != nil
            ? ReplyFrames.reset(answering: parsed) : ReplyFrames.unreachable(unreachable, answering: frame, parsed)
        if let reply { injected.append(reply) }
    }

    // One record a destination and reason each second, with the count of its repeats.
    private func noteRefusal(_ state: inout State, reason: EgressReason, parsed: ParsedFrame) {
        let ip = parsed.ip
        var port: UInt16?
        var transport = "ethernet"
        switch ip?.transport {
        case .tcp(let tcp)?: (port, transport) = (tcp.destinationPort, "tcp")
        case .udp(let udp)?: (port, transport) = (udp.destinationPort, "udp")
        case .icmp?: transport = ip?.source.isIPv6 == true ? "icmpv6" : "icmp"
        case .other(let number)?: transport = "ip \(number)"
        case nil: if case .arp = parsed.content { transport = "arp" }
        }
        let address = ip?.destination.description ?? parsed.destination.description
        let key = "\(transport) \(address) \(port ?? 0) \(reason.rawValue)"
        if var held = state.refusals[key] {
            held.count += 1
            state.refusals[key] = held
            return
        }
        state.refusals[key] = (
            .connection(
                transport: transport, source: ip?.source.description ?? parsed.source.description, address: address,
                port: port, decision: .refused, reason: reason, machine: machine), 1
        )
    }

    private func connectionRecord(
        _ key: FlowKey, _ flow: Flow, decision: EgressRecord.Decision, reason: EgressReason
    ) -> EgressRecord {
        .connection(
            transport: Self.transportName(key.protocolNumber), source: key.guest.description,
            address: key.remote.description,
            port: key.protocolNumber == IPProtocol.tcp || key.protocolNumber == IPProtocol.udp ? key.remotePort : nil,
            name: flow.name?.text, nameSource: flow.nameSource, decision: decision, reason: reason, rule: flow.rule,
            machine: machine)
    }

    private func recordEnds(_ ended: [(FlowKey, Flow)], _ state: inout State, now: UInt64) {
        for (key, flow) in ended where flow.decision == .allowed || flow.decision == .held {
            var record = EgressRecord(time: .now, machine: machine, type: .end)
            record.transport = Self.transportName(key.protocolNumber)
            record.address = key.remote.description
            record.port = key.remotePort
            record.bytesOut = flow.bytesOut
            record.bytesIn = flow.bytesIn
            record.duration = Milliseconds(Int64((now &- flow.created) / 1_000_000))
            state.pending.append(record)
        }
    }

    private func allowReply(_ state: inout State, now: UInt64) -> Bool {
        let second = now / 1_000_000_000
        if second != state.replySecond {
            state.replySecond = second
            state.repliesThisSecond = 0
        }
        guard state.repliesThisSecond < limits.repliesPerSecond else { return false }
        state.repliesThisSecond += 1
        return true
    }

    // MARK: - Policy changes

    // Flows the new policy refuses are reset both ways (TCP) or refused from now on, with reason policy_changed.
    private func endRefusedFlows(_ state: inout State, now: UInt64, policyChanged: Bool = true) -> [[UInt8]] {
        var toRemote: [[UInt8]] = []
        var injected: [[UInt8]] = []
        for (key, flow) in state.flows.flows where flow.fromGuest {
            guard
                flow.decision == .allowed || flow.decision == .held
                    || {
                        if case .diverted = flow.decision { true } else { false }
                    }()
            else { continue }
            // By the key's class, never by its address alone (ADR-0153 point 6).
            let destination = state.hosts.classifyFrame(key.remote, toMacMAC: key.remoteIsMac)
            let refusal: EgressReason?
            if destination == .never {
                refusal = .loopback
            } else if let name = flow.name, destination != .host || state.policy.mode != .allowlist,
                flow.nameSource != .dns || key.remotePort == 443 || key.remotePort == 80
            {
                let transport: EgressTransport = key.protocolNumber == IPProtocol.udp ? .udp : .tcp
                refusal =
                    state.policy.allowsName(name, transport: transport, port: key.remotePort) == nil ? .noRule : nil
            } else {
                let names = state.names.names(for: key.remote, at: now)
                let verdict = state.policy.verdict(for: key, destination: destination, names: names)
                if case .refused(let reason) = verdict { refusal = reason } else { refusal = nil }
            }
            guard let refusal else { continue }
            let reason = refusal == .loopback || !policyChanged ? refusal : .policyChanged
            var ended = flow
            ended.decision = .refused(reason)
            state.flows[key] = ended
            state.refused += 1
            state.pending.append(connectionRecord(key, ended, decision: .refused, reason: reason))
            if key.protocolNumber == IPProtocol.tcp, let resets = resets(of: key, flow, guardian: state.guardian) {
                toRemote.append(resets.toRemote)
                if allowReply(&state, now: now) { injected.append(resets.toGuest) }
            }
        }
        queueToGuest(&state, injected)
        return toRemote
    }

    // RSTs at the sequence each side expects (RFC 5961 3), between the guest's MAC and the Mac's.
    private func resets(of key: FlowKey, _ flow: Flow, guardian: LinkGuard?, macs: (guest: MAC, mac: MAC)? = nil)
        -> (toGuest: [UInt8], toRemote: [UInt8])?
    {
        guard key.protocolNumber == IPProtocol.tcp,
            let guestMAC = macs?.guest ?? guardian?.guestMAC, let macMAC = macs?.mac ?? guardian?.macMAC
        else { return nil }
        let toGuest = ReplyFrames.tcpFrame(
            source: macMAC, destination: guestMAC, from: key.remote, to: key.guest,
            ReplyFrames.TCPSegment(
                sourcePort: key.remotePort, destinationPort: key.guestPort, sequence: flow.remoteNext,
                acknowledgment: flow.guestNext, flags: [.rst, .ack]))
        let toRemote = ReplyFrames.tcpFrame(
            source: guestMAC, destination: macMAC, from: key.guest, to: key.remote,
            ReplyFrames.TCPSegment(
                sourcePort: key.guestPort, destinationPort: key.remotePort, sequence: flow.guestNext,
                acknowledgment: flow.remoteNext, flags: [.rst, .ack]))
        return (toGuest, toRemote)
    }

    // MARK: - Upkeep

    private func tick() {
        let now = clock()
        let (late, toRemote, port) = state.withLock {
            state -> ([(DNSForwarder.PendingKey, DNSForwarder.Pending)], [[UInt8]], Port?) in
            let ended = state.flows.expire(at: now, holdWait: UInt64(TLSHold.wait / .nanoseconds(1)))
            var toRemote: [[UInt8]] = []
            var injected: [[UInt8]] = []
            for (key, flow) in ended where flow.decision == .held {
                state.refused += 1
                state.pending.append(connectionRecord(key, flow, decision: .refused, reason: .noServerName))
                if let resets = resets(of: key, flow, guardian: state.guardian) {
                    toRemote.append(resets.toRemote)
                    if allowReply(&state, now: now) { injected.append(resets.toGuest) }
                }
            }
            let late = releaseAwaiting(&state, route: nil) { now &- $0.since >= Self.routeWait }
            state.lookingUp = state.lookingUp.filter { now &- $0.value < Self.routeWait }
            toRemote += late.toRemote
            injected += late.toGuest
            queueToGuest(&state, injected)
            if now / 1_000_000_000 != state.recordSecond {
                releaseRefusals(&state)
            }
            recordEnds(ended.filter { $0.1.decision != .held }, &state, now: now)
            return (state.forwarder.unanswered(at: now), toRemote, state.port.port)
        }
        port?.writeUpstream(toRemote)
        port?.notifyReadable()
        let reachesBeyond = state.withLock { $0.network?.mode != .hostOnly }
        for (key, entry) in late {
            resolveQuery(
                entry.query, guest: key.guest, guestPort: key.guestPort, server: entry.server,
                macs: (entry.guestMAC, entry.serverMAC), reachesBeyond: reachesBeyond)
        }
        flush()
    }

    // Each refusal coalesced in the second, with the count of its repeats.
    private func releaseRefusals(_ state: inout State) {
        for (_, held) in state.refusals {
            var record = held.record
            record.count = held.count > 1 ? held.count : nil
            state.pending.append(record)
        }
        state.refusals = [:]
    }

    // Records go out in batches, at most 200 a second; past that, one `suppressed` record counts the rest, at once in
    // the last batch.
    private func flush(last: Bool = false) {
        let batch = nextBatch(last: last)
        if !batch.isEmpty { continuation.yield(batch) }
    }

    public func takePending() -> [EgressRecord] {
        nextBatch(releasingRefusals: true)
    }

    private func nextBatch(last: Bool = false, releasingRefusals: Bool = false) -> [EgressRecord] {
        let now = clock()
        return state.withLock { state -> [EgressRecord] in
            if releasingRefusals {
                releaseRefusals(&state)
            }
            let second = now / 1_000_000_000
            var out: [EgressRecord] = []
            if second != state.recordSecond {
                if let record = suppressedRecord(&state) { out.append(record) }
                state.recordSecond = second
                state.recordsThisSecond = 0
            }
            let room = max(0, limits.recordsPerSecond - state.recordsThisSecond)
            out += state.pending.prefix(room)
            state.suppressed += max(0, state.pending.count - room)
            state.recordsThisSecond += min(room, state.pending.count)
            state.pending = []
            if last, let record = suppressedRecord(&state) { out.append(record) }
            return out
        }
    }

    private func suppressedRecord(_ state: inout State) -> EgressRecord? {
        guard state.suppressed > 0 else { return nil }
        var record = EgressRecord(time: .now, machine: machine, type: .suppressed)
        record.suppressed = state.suppressed
        state.suppressed = 0
        return record
    }

    // MARK: - Helpers

    func send(_ frames: [[UInt8]]) {
        guard !frames.isEmpty else { return }
        let port = state.withLock { $0.port.port }
        port?.writeUpstream(frames)
        port?.notifyReadable()
    }

    func queueToGuest(_ state: inout State, _ frames: [[UInt8]]) {
        for frame in frames where state.toGuest.count < limits.injectedQueue {
            state.toGuest.append(frame)
        }
    }

    func takeToGuest(generation: Int, room: Int) -> [[UInt8]] {
        state.withLock { state in
            guard state.generation == generation, !state.toGuest.isEmpty else { return [] }
            let taken = Array(state.toGuest.prefix(room))
            state.toGuest.removeFirst(taken.count)
            return taken
        }
    }

    func gatewayAddress(_ state: State, ipv6: Bool) -> HostAddress? {
        guard let network = state.network else { return nil }
        if ipv6 { return network.gatewayIPv6.map { .v6(IPv6Bits($0.bytes)) } }
        return network.gateway.map { .v4($0.value) }
    }

    private func isEchoRequest(_ icmp: ICMPHeader, ipv6: Bool) -> Bool {
        ipv6 ? icmp.type == 128 : icmp.type == 8
    }

    private func track(_ flow: inout Flow, _ ip: IPHeader, fromGuest: Bool) {
        guard case .tcp(let tcp) = ip.transport else { return }
        var length = UInt32(ip.payloadLength)
        if tcp.flags.contains(.syn) { length &+= 1 }
        if tcp.flags.contains(.fin) { length &+= 1 }
        let next = tcp.sequence &+ length
        if fromGuest {
            if Int32(bitPattern: next &- flow.guestNext) > 0 || flow.guestNext == 0 { flow.guestNext = next }
            if tcp.flags.contains(.fin) { flow.guestFinished = true }
        } else {
            if Int32(bitPattern: next &- flow.remoteNext) > 0 || flow.remoteNext == 0 { flow.remoteNext = next }
            if tcp.flags.contains(.fin) { flow.remoteFinished = true }
            if tcp.flags.contains(.syn) { flow.established = true }
        }
        if tcp.flags.contains(.rst) { flow.reset = true }
    }

    // `linkPeer` is the frame's Ethernet destination from the guest and its source from the network.
    static func key(_ ip: IPHeader, fromGuest: Bool, linkPeer: MAC, macMAC: MAC?) -> FlowKey? {
        let (local, remote) = fromGuest ? (ip.source, ip.destination) : (ip.destination, ip.source)
        let remoteIsMac = FlowKey.remoteIsMac(remote, linkPeer: linkPeer, macMAC: macMAC)
        switch ip.transport {
        case .tcp(let tcp):
            return FlowKey(
                protocolNumber: IPProtocol.tcp, guest: local,
                guestPort: fromGuest ? tcp.sourcePort : tcp.destinationPort,
                remote: remote, remotePort: fromGuest ? tcp.destinationPort : tcp.sourcePort, remoteIsMac: remoteIsMac)
        case .udp(let udp):
            return FlowKey(
                protocolNumber: IPProtocol.udp, guest: local,
                guestPort: fromGuest ? udp.sourcePort : udp.destinationPort,
                remote: remote, remotePort: fromGuest ? udp.destinationPort : udp.sourcePort, remoteIsMac: remoteIsMac)
        case .icmp(let icmp) where [0, 8, 128, 129].contains(icmp.type):
            return FlowKey(
                protocolNumber: ip.protocolNumber, guest: local, guestPort: icmp.identifier, remote: remote,
                remotePort: icmp.identifier, remoteIsMac: remoteIsMac)
        default:
            return nil
        }
    }

    static func transportName(_ number: UInt8) -> String {
        switch number {
        case IPProtocol.tcp: "tcp"
        case IPProtocol.udp: "udp"
        case IPProtocol.icmp: "icmp"
        case IPProtocol.icmpv6: "icmpv6"
        default: "ip \(number)"
        }
    }

    static func moved(_ ip: IPHeader, source: HostAddress? = nil, destination: HostAddress? = nil) -> IPHeader {
        var moved = ip
        if let source { moved.source = source }
        if let destination { moved.destination = destination }
        return moved
    }

    // The SYN without its data and with its Fast Open option made no-ops.
    static func withoutFastOpen(_ frame: UnsafeRawBufferPointer, _ ip: IPHeader, _ tcp: TCPHeader) -> [UInt8] {
        var bytes = Array(frame[0..<ip.payloadOffset])
        bytes.withUnsafeMutableBytes { buffer in
            var cursor = ip.transportOffset + 20
            let end = ip.transportOffset + tcp.headerLength
            while cursor < end {
                let kind = buffer[cursor]
                if kind == 0 { break }
                if kind == 1 {
                    cursor += 1
                    continue
                }
                guard cursor + 1 < end else { break }
                let length = max(Int(buffer[cursor + 1]), 2)
                if kind == 34 {
                    for index in cursor..<min(cursor + length, end) { buffer[index] = 1 }
                }
                cursor += length
            }
            let newTotal = ip.payloadOffset - ip.offset
            if ip.source.isIPv6 {
                buffer.store(UInt16(newTotal - 40), at: ip.offset + 4)
            } else {
                buffer.store(UInt16(newTotal), at: ip.offset + 2)
            }
            var shrunk = ip
            shrunk.totalLength = newTotal
            shrunk.payloadLength = 0
            Checksum.complete(buffer, shrunk)
        }
        return bytes
    }
}

extension CompiledPolicy.Verdict {
    var reason: EgressReason {
        switch self {
        case .address(let rule): rule == "open" ? .open : .rule
        case .name: .rule
        case .refused(let reason): reason
        }
    }
}

extension CompiledPolicy {
    // A new flow by its key: TCP and UDP by transport and port, echo by any rule for its address.
    func verdict(for key: FlowKey, destination: HostDestination, names: [DomainName]) -> Verdict {
        switch key.protocolNumber {
        case IPProtocol.tcp:
            verdict(to: key.remote, transport: .tcp, port: key.remotePort, destination: destination, names: names)
        case IPProtocol.udp:
            verdict(to: key.remote, transport: .udp, port: key.remotePort, destination: destination, names: names)
        default:
            echoVerdict(to: key.remote, destination: destination, names: names)
        }
    }

    // ICMP echo goes to an address some rule allows, whatever its ports; to the Mac through any `host` rule.
    func echoVerdict(to address: HostAddress, destination: HostDestination, names: [DomainName]) -> Verdict {
        switch mode {
        case .open: return destination == .never ? .refused(.loopback) : .address(rule: "open")
        case .blocked: return .refused(.blockedMode)
        case .allowlist: break
        }
        switch destination {
        case .never: return .refused(.loopback)
        case .host:
            return rules.first { $0.source.destination == .host }.map { .address(rule: $0.text) } ?? .refused(.host)
        case .elsewhere: break
        }
        for rule in rules {
            switch rule.source.destination {
            case .addresses where rule.range?.contains(address) == true: return .address(rule: rule.text)
            case .name(let pattern):
                if let name = names.first(where: pattern.matches) { return .name(rule: rule.text, name: name) }
            default: break
            }
        }
        return .refused(.noRule)
    }
}
