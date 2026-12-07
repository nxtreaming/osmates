import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Services in the guest that a test names by transport and port.
public final class FakeGuestTunnels: Sendable {
    public enum Service: Sendable, Equatable {
        // Echoes what it gets, and ends its writing after the host's end.
        case echo
        // Nothing listens: the connect is refused.
        case refuse
        // Takes up to `capacity` bytes and reads no more until `drain`, as a reader that stalls.
        case sink(capacity: Int)
        // Sends its bytes and closes first, as HTTP/1.0 does.
        case sendsAndCloses(Data)
        // Resets the connection at once.
        case resets
        // The connect fails, with this reason from the guest, which the fake escapes and cuts as the client does.
        case fails(String)
        case datagramEcho
        // The port is closed: the first datagram draws a port unreachable.
        case datagramRefused
    }

    public struct InFlight: Sendable, Equatable {
        public var opens = 0
        public var sends = 0
        public var reads = 0
        public var closes = 0

        public var total: Int { opens + sends + reads + closes }
    }

    private struct Tunnel {
        var transport: ForwardTransport
        var port: UInt16
        var service: Service
        var address: IPAddress
        var taken: UInt64 = 0
        var queued = 0
        var received = Data()
        var heldStart: UInt64 = 0
        var held = Data()
        var end: GuestTunnelEnd?
        var inputClosed = false
        var dropped: UInt64 = 0
    }

    private struct State {
        var services: [String: Service] = [:]
        var addresses: [IPAddress] = [.ipv4(IPv4Address(0xC0A8_4002))]
        var tunnels: [String: Tunnel] = [:]
        var opened: [GuestTunnelRequest] = []
        var closed: [(tunnel: String, reset: Bool)] = []
        var received: [UInt16: Data] = [:]
        var inFlight = InFlight()
        var most = InFlight()
        var mostTotal = 0
        var queueLimit = GuestTunnelLimits.maximumQueued
        var sent: [Int] = []
        var openAnswerDelay: Duration?
        var mostSendsAndCloses = 0
    }

    private let state = Mutex(State())
    private let changes = FakeSignal()

    public init() {}

    // The agent's words.
    static func noSuchTunnel(_ id: String) -> String {
        "there is no tunnel \"\(id)\""
    }

    private static func key(_ transport: ForwardTransport, _ port: UInt16) -> String {
        "\(transport.rawValue)/\(port)"
    }

    public func serve(_ service: Service, on port: UInt16, transport: ForwardTransport = .tcp) {
        state.withLock { $0.services[Self.key(transport, port)] = service }
    }

    // The clock its delays pass on, which tests move.
    public var clock: any Clock<Duration> {
        get { delayClock.withLock { $0 } }
        set { delayClock.withLock { $0 = newValue } }
    }

    private let delayClock = Mutex<any Clock<Duration>>(ContinuousClock())

    // A first open's answer comes this late, after the agent opened the tunnel, so that a caller that gives up on it
    // leaves the tunnel open.
    public var openAnswerDelay: Duration? {
        get { state.withLock { $0.openAnswerDelay } }
        set { state.withLock { $0.openAnswerDelay = newValue } }
    }

    // The agent's restart, or a restore of the guest's memory: it holds no tunnel.
    public func forgetAll() {
        state.withLock { $0.tunnels = [:] }
        changes.changed()
    }

    public var opened: [GuestTunnelRequest] {
        state.withLock { $0.opened }
    }

    public var closed: [(tunnel: String, reset: Bool)] {
        state.withLock { $0.closed }
    }

    public var openTunnels: Int {
        state.withLock { $0.tunnels.count }
    }

    // What the guest's services on the port took, from every tunnel to it.
    public func received(on port: UInt16) -> Data {
        state.withLock { $0.received[port] ?? Data() }
    }

    // The bytes of each send, in order, of every tunnel.
    public var sentBytes: [Int] {
        state.withLock { $0.sent }
    }

    // The most requests of each kind in flight at once.
    public var mostInFlight: InFlight {
        state.withLock { $0.most }
    }

    // What each UDP tunnel to the port reports as datagrams it dropped, in all.
    public func reportDropped(_ count: UInt64, on port: UInt16) {
        state.withLock { state in
            for (id, tunnel) in state.tunnels where tunnel.transport == .udp && tunnel.port == port {
                state.tunnels[id]?.dropped = count
            }
        }
        changes.changed()
    }

    // Lets the sinks take more.
    public func drain() {
        state.withLock { state in
            for id in state.tunnels.keys {
                state.tunnels[id]?.queued = 0
            }
        }
        changes.changed()
    }

    private func inFlight(_ change: (inout InFlight) -> Void) {
        state.withLock { state in
            change(&state.inFlight)
            state.most.opens = max(state.most.opens, state.inFlight.opens)
            state.most.sends = max(state.most.sends, state.inFlight.sends)
            state.most.reads = max(state.most.reads, state.inFlight.reads)
            state.most.closes = max(state.most.closes, state.inFlight.closes)
            state.mostTotal = max(state.mostTotal, state.inFlight.total)
            state.mostSendsAndCloses = max(state.mostSendsAndCloses, state.inFlight.sends + state.inFlight.closes)
        }
    }

    // The most sends and closes in flight at once, together.
    public var mostSendsAndCloses: Int {
        state.withLock { $0.mostSendsAndCloses }
    }

    // The most requests in flight at once, of every kind together.
    public var mostAtOnce: Int {
        state.withLock { $0.mostTotal }
    }

    func open(_ request: GuestTunnelRequest, answer: () async throws -> Void) async throws -> IPAddress {
        inFlight { $0.opens += 1 }
        defer { inFlight { $0.opens -= 1 } }
        try await answer()
        let address = try state.withLock { state throws(ServiceError) in
            state.opened.append(request)
            if request.again {
                guard let tunnel = state.tunnels[request.id] else {
                    throw .noSuchGuestTunnel(Self.noSuchTunnel(request.id))
                }
                return tunnel.address
            }
            guard state.tunnels[request.id] == nil else { throw .guestRequestFailed("tunnel \(request.id) is in use") }
            let address: IPAddress
            switch request.target {
            case .localhost:
                address = .ipv4(IPv4Address(0x7F00_0001))
            case .address(let target):
                guard target.isLoopback || state.addresses.contains(target) else {
                    throw .guestConnectFailed(.notThisGuest, "the guest has no address \(target)")
                }
                address = target
            }
            let service = state.services[Self.key(request.transport, request.port)] ?? .refuse
            if case .fails(let reason) = service {
                throw .guestConnectFailed(.unreachable, GuestText.capped(GuestText.escaped(reason)))
            }
            if service == .refuse, request.transport == .tcp {
                throw .guestConnectFailed(
                    .refused, "nothing listens on \(request.target.endpoint(request.port)) in the guest")
            }
            var tunnel = Tunnel(
                transport: request.transport, port: request.port, service: service, address: address)
            switch service {
            case .sendsAndCloses(let data):
                tunnel.held = data
                tunnel.end = .eof
            case .resets:
                tunnel.end = .reset
            default:
                break
            }
            state.tunnels[request.id] = tunnel
            return address
        }
        if !request.again, let delay = openAnswerDelay {
            try await clock.sleep(for: delay)
        }
        return address
    }

    func send(_ data: Data, at offset: UInt64, closing: Bool, to id: String, answer: () async throws -> Void)
        async throws -> GuestTunnelTaken
    {
        inFlight { $0.sends += 1 }
        defer { inFlight { $0.sends -= 1 } }
        try await answer()
        let taken = try state.withLock { state throws(ServiceError) in
            guard var tunnel = state.tunnels[id] else { throw .noSuchGuestTunnel(Self.noSuchTunnel(id)) }
            guard offset <= tunnel.taken else {
                throw .guestRequestFailed("offset \(offset) is beyond the \(tunnel.taken) bytes taken")
            }
            if let end = tunnel.end, end != .eof { throw .guestInputClosed }
            let end = offset + UInt64(data.count)
            var fresh = Data(data.dropFirst(Int(min(UInt64(data.count), tunnel.taken - offset))))
            if !fresh.isEmpty {
                guard !tunnel.inputClosed else { throw .guestInputClosed }
                let room = Self.room(of: tunnel, limit: state.queueLimit)
                if tunnel.transport == .udp {
                    var fitting = 0
                    for datagram in GuestTunnelFrames.split(fresh) ?? [] {
                        let next = fitting + GuestTunnelFrames.header + datagram.count
                        guard next <= room else { break }
                        fitting = next
                    }
                    fresh = fresh.prefix(fitting)
                } else {
                    fresh = fresh.prefix(room)
                }
                tunnel.taken += UInt64(fresh.count)
                tunnel.received.append(fresh)
                state.received[tunnel.port, default: Data()].append(fresh)
                switch tunnel.service {
                case .echo, .datagramEcho: tunnel.held.append(fresh)
                case .sink: tunnel.queued += fresh.count
                case .datagramRefused: tunnel.end = .refused
                default: break
                }
            }
            if closing && tunnel.taken == end {
                tunnel.inputClosed = true
                if tunnel.service == .echo, tunnel.end == nil {
                    tunnel.end = .eof
                }
            }
            state.tunnels[id] = tunnel
            state.sent.append(data.count)
            return GuestTunnelTaken(taken: tunnel.taken, room: Self.room(of: tunnel, limit: state.queueLimit))
        }
        changes.changed()
        return taken
    }

    private static func room(of tunnel: Tunnel, limit: Int) -> Int {
        switch tunnel.service {
        case .sink(let capacity): max(0, min(capacity, limit) - tunnel.queued)
        default: limit
        }
    }

    func read(
        _ id: String, at offset: UInt64, length: Int, waiting wait: Duration, room: Bool,
        answer: () async throws -> Void
    ) async throws -> GuestTunnelChunk {
        inFlight { $0.reads += 1 }
        defer { inFlight { $0.reads -= 1 } }
        try await answer()
        let deadline = ContinuousClock.now + wait
        while true {
            let seen = changes.version
            let chunk = try state.withLock { state throws(ServiceError) -> GuestTunnelChunk? in
                guard var tunnel = state.tunnels[id] else { throw .noSuchGuestTunnel(Self.noSuchTunnel(id)) }
                guard offset >= tunnel.heldStart else { throw .guestOutputDiscarded(available: tunnel.heldStart) }
                let produced = tunnel.heldStart + UInt64(tunnel.held.count)
                guard offset <= produced else { throw .guestRequestFailed("offset \(offset) is beyond \(produced)") }
                tunnel.held.removeFirst(Int(offset - tunnel.heldStart))
                tunnel.heldStart = offset
                state.tunnels[id] = tunnel
                let roomNow = Self.room(of: tunnel, limit: state.queueLimit)
                let ready = !tunnel.held.isEmpty || tunnel.end != nil || (room && roomNow >= GuestTunnelLimits.roomMark)
                guard ready || ContinuousClock.now >= deadline else { return nil }
                var count = min(length, tunnel.held.count)
                if tunnel.transport == .udp {
                    var whole = 0
                    for datagram in GuestTunnelFrames.split(tunnel.held) ?? [] {
                        let next = whole + GuestTunnelFrames.header + datagram.count
                        guard next <= count else { break }
                        whole = next
                    }
                    count = whole
                }
                let data = Data(tunnel.held.prefix(count))
                let end = count == tunnel.held.count ? tunnel.end : nil
                return GuestTunnelChunk(
                    data: data, offset: offset, taken: tunnel.taken, room: roomNow, end: end, dropped: tunnel.dropped)
            }
            if let chunk { return chunk }
            await changes.wait(after: seen, upTo: deadline - ContinuousClock.now)
            try Task.checkCancellation()
        }
    }

    func close(_ id: String, reset: Bool, answer: () async throws -> Void) async throws {
        inFlight { $0.closes += 1 }
        defer { inFlight { $0.closes -= 1 } }
        try await answer()
        state.withLock { state in
            state.closed.append((id, reset))
            state.tunnels[id] = nil
        }
        changes.changed()
    }
}
