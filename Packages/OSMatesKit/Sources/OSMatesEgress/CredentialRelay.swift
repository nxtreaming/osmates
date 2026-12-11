import Foundation
import Network
import OSMatesDomain
import Synchronization

// A guest's first bytes on a flow the filter diverted to a granted host's address, read until its ClientHello names a
// server, across segments and records, at most 16 KiB (RFC 8446 5.1, RFC 6066 3).
struct ClientHelloBuffer: Sendable {
    static let limit = TLSClientHello.maximum

    enum Reading: Hashable, Sendable {
        case needMore
        // The guest's hello to a host of the routes, which goes to osmatesd's listener.
        case route(CredentialHost)
        // A hello to another name, which goes where the guest connected as the filter would let it.
        case other(serverName: String?)
        case notHello
    }

    private(set) var bytes: [UInt8] = []

    mutating func take(_ data: some Collection<UInt8>, port: UInt16, routes: CredentialRoutes?) -> Reading {
        bytes += data
        guard bytes.count <= Self.limit else { return .notHello }
        switch TLSClientHello.read(bytes) {
        case .needMore: return bytes.count >= Self.limit ? .notHello : .needMore
        case .notHello: return .notHello
        case .hello(let serverName, _):
            if let host = Self.route(serverName: serverName, port: port, routes: routes) { return .route(host) }
            return .other(serverName: serverName)
        }
    }

    // The host of the routes the hello names, by its name without case or a trailing dot and the flow's port.
    static func route(serverName: String?, port: UInt16, routes: CredentialRoutes?) -> CredentialHost? {
        guard let serverName, let routes else { return nil }
        let host = CredentialHost(name: CredentialHost.name(of: serverName), port: port)
        return routes.routes(host) ? host : nil
    }
}

// A diverted flow to a granted host's address and port (ADR-0160 point 5): its hello read, then either handed to
// osmatesd's listener on 127.0.0.1, admitted there by the connection's source port, or, for another name, sent where the
// guest connected once the filter's checks pass. Bytes move one read at a time each way, so a slow side holds the other
// back.
final class CredentialRelay: DivertedConnection, @unchecked Sendable {
    private let guestConnection: NWConnection
    private var other: NWConnection?
    private let entry: DivertEntry
    private let guest: HostAddress
    private let guestPort: UInt16
    private weak var filter: EgressFilter?
    private let connector: UpstreamConnector
    private let ended: @Sendable (ObjectIdentifier) -> Void
    private var hello = ClientHelloBuffer()
    private var queue: DispatchQueue?
    private var isEnded = false
    private var finished = (guest: false, other: false)

    init(
        connection: NWConnection, entry: DivertEntry, guest: HostAddress, guestPort: UInt16, filter: EgressFilter,
        connector: UpstreamConnector, ended: @escaping @Sendable (ObjectIdentifier) -> Void
    ) {
        guestConnection = connection
        self.entry = entry
        self.guest = guest
        self.guestPort = guestPort
        self.filter = filter
        self.connector = connector
        self.ended = ended
    }

    func start(on queue: DispatchQueue) {
        self.queue = queue
        guestConnection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.end(reset: false)
            default: break
            }
        }
        guestConnection.start(queue: queue)
        readHello()
    }

    private func readHello() {
        guestConnection.receive(minimumIncompleteLength: 1, maximumLength: ClientHelloBuffer.limit) {
            [weak self] data, _, isComplete, error in
            guard let self, !self.isEnded else { return }
            guard error == nil, let data, !data.isEmpty else { return self.end(reset: true) }
            switch self.hello.take(data, port: self.entry.remotePort, routes: self.filter?.credentialRoutes) {
            case .needMore:
                guard !isComplete else { return self.end(reset: true) }
                self.readHello()
            case .notHello:
                self.filter?.recordHello(
                    nil, entry: self.entry, guest: self.guest, port: self.guestPort, allowed: false,
                    reason: .notInspectable)
                self.end(reset: true)
            case .route(let host):
                self.handOver(host)
            case .other(let serverName):
                self.passOn(serverName)
            }
        }
    }

    // To osmatesd's listener, whose connection takes the guest's flow once the worker admitted its source port.
    private func handOver(_ host: CredentialHost) {
        guard let queue, let filter, let routes = filter.credentialRoutes,
            let port = NWEndpoint.Port(rawValue: routes.port)
        else { return end(reset: true) }
        let connection = NWConnection(host: .ipv4(.loopback), port: port, using: .tcp)
        other = connection
        // A refused connection waits for another path instead of failing.
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.admit(connection, host: host, filter: filter, queue: queue)
            case .waiting, .failed, .cancelled:
                self?.end(reset: true)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    // The connection's source port, which osmatesd takes as the guest's flow to `host` once the worker says so.
    private func admit(_ connection: NWConnection, host: CredentialHost, filter: EgressFilter, queue: DispatchQueue) {
        guard !isEnded else { return }
        connection.stateUpdateHandler = { [weak self] state in
            if case .cancelled = state { self?.end(reset: false) }
            if case .failed = state { self?.end(reset: true) }
        }
        guard case .hostPort(_, let local)? = connection.currentPath?.localEndpoint else { return end(reset: true) }
        let admitted: @Sendable (Bool) -> Void = { [weak self] admitted in
            queue.async { self?.admitted(admitted, connection, host: host, filter: filter) }
        }
        Task {
            admitted(await filter.admitCredential(sourcePort: local.rawValue, host: host))
        }
    }

    private func admitted(_ admitted: Bool, _ connection: NWConnection, host: CredentialHost, filter: EgressFilter) {
        guard !isEnded else { return }
        filter.recordHello(
            host.name, entry: entry, guest: guest, port: guestPort, allowed: admitted,
            reason: admitted ? .credential : .upstream)
        admitted ? splice(connection) : end(reset: true)
    }

    // Where the guest connected, as the filter decides another name on the port.
    private func passOn(_ serverName: String?) {
        guard let filter else { return end(reset: true) }
        let queue = queue
        filter.checkHello(serverName, entry: entry, guest: guest, port: guestPort) { [weak self] passes in
            queue?.async { self?.connectOn(passes) }
        }
    }

    private func connectOn(_ passes: Bool) {
        guard !isEnded else { return }
        guard passes, connector.permits(entry.remote), let queue, let port = NWEndpoint.Port(rawValue: entry.remotePort)
        else { return end(reset: true) }
        let connection = NWConnection(
            host: NWEndpoint.Host(entry.remote.description), port: port, using: connector.parameters())
        other = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.splice(connection)
            case .waiting, .failed: self?.end(reset: true)
            case .cancelled: self?.end(reset: false)
            default: break
            }
        }
        connection.start(queue: queue)
    }

    // The hello first, then both ways.
    private func splice(_ connection: NWConnection) {
        connection.send(
            content: Data(hello.bytes),
            completion: .contentProcessed { [weak self] error in
                guard let self, !self.isEnded else { return }
                guard error == nil else { return self.end(reset: true) }
                self.pump(from: self.guestConnection, to: connection, fromGuest: true)
                self.pump(from: connection, to: self.guestConnection, fromGuest: false)
            })
    }

    private func pump(from source: NWConnection, to target: NWConnection, fromGuest: Bool) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, !self.isEnded else { return }
            guard error == nil else { return self.end(reset: true) }
            guard let data, !data.isEmpty else {
                return isComplete
                    ? self.finish(target, fromGuest: fromGuest)
                    : self.pump(from: source, to: target, fromGuest: fromGuest)
            }
            target.send(
                content: data,
                completion: .contentProcessed { [weak self] error in
                    guard let self, !self.isEnded else { return }
                    guard error == nil else { return self.end(reset: true) }
                    isComplete
                        ? self.finish(target, fromGuest: fromGuest)
                        : self.pump(from: source, to: target, fromGuest: fromGuest)
                })
        }
    }

    // One way ended: the other side is told, and the relay ends once both ways have.
    private func finish(_ target: NWConnection, fromGuest: Bool) {
        target.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
        if fromGuest { finished.guest = true } else { finished.other = true }
        if finished.guest, finished.other { end(reset: false) }
    }

    func cancel() {
        end(reset: true)
    }

    private func end(reset: Bool) {
        guard !isEnded else { return }
        isEnded = true
        if reset {
            guestConnection.forceCancel()
            other?.forceCancel()
        } else {
            guestConnection.cancel()
            other?.cancel()
        }
        ended(ObjectIdentifier(self))
    }
}

// The authority's revocation list on the gateway's revocation port (ADR-0160 point 6), where a leaf's distribution
// point names it: one GET or HEAD of its path, then the connection closes. Anything else gets 404.
final class RevocationResponder: DivertedConnection, @unchecked Sendable {
    static let headLimit = 8 * 1024

    private let connection: NWConnection
    private weak var filter: EgressFilter?
    private let ended: @Sendable (ObjectIdentifier) -> Void
    private var head: [UInt8] = []
    private var isEnded = false

    init(connection: NWConnection, filter: EgressFilter, ended: @escaping @Sendable (ObjectIdentifier) -> Void) {
        self.connection = connection
        self.filter = filter
        self.ended = ended
    }

    func start(on queue: DispatchQueue) {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.end()
            default: break
            }
        }
        connection.start(queue: queue)
        read()
    }

    private func read() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.headLimit) {
            [weak self] data, _, isComplete, error in
            guard let self, !self.isEnded else { return }
            guard error == nil, let data else { return self.connection.forceCancel() }
            self.head += data
            if let answer = Self.answer(to: self.head, list: self.filter?.credentialRoutes?.revocationList) {
                self.connection.send(content: Data(answer), completion: .contentProcessed { _ in })
                self.connection.send(
                    content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
                return
            }
            guard self.head.count < Self.headLimit, !isComplete else { return self.connection.forceCancel() }
            self.read()
        }
    }

    // Nil while the request's head is not whole.
    static func answer(to bytes: [UInt8], list: Data?) -> [UInt8]? {
        let end = Array("\r\n\r\n".utf8)
        guard bytes.count >= 4,
            let at = (0...(bytes.count - 4)).first(where: { bytes[$0..<($0 + 4)].elementsEqual(end) })
        else { return nil }
        let line = bytes[..<at].split(separator: UInt8(ascii: "\r"), maxSplits: 1).first ?? []
        let parts = line.split(separator: UInt8(ascii: " "), omittingEmptySubsequences: false).map {
            String(decoding: $0, as: UTF8.self)
        }
        let found =
            parts.count == 3 && ["GET", "HEAD"].contains(parts[0]) && parts[1] == CredentialRoutes.revocationPath
            && parts[2].hasPrefix("HTTP/1.")
        guard found, let list else {
            return Array("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        let head =
            "HTTP/1.1 200 OK\r\nContent-Type: application/pkix-crl\r\nContent-Length: \(list.count)\r\n"
            + "Cache-Control: max-age=3600\r\nConnection: close\r\n\r\n"
        return Array(head.utf8) + (parts[0] == "HEAD" ? [] : Array(list))
    }

    func cancel() {
        connection.forceCancel()
    }

    private func end() {
        guard !isEnded else { return }
        isEnded = true
        ended(ObjectIdentifier(self))
    }
}
