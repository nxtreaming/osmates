import Foundation
import Network
import OSMatesDomain
import Synchronization

// The divert seam (ADR-0086 decision 7): the filter rewrites a chosen TCP flow to a listener of the worker's on the
// Mac's address on the network, and the replies back, so the Mac's TCP ends the flow. Listening and accepting need no
// Local Network access (TN3179). DNS over TCP, port 80 under name rules, flows to a granted host's address and the
// gateway's revocation port while the machine has credential routes use it (ADR-0160).
enum DivertKind: Hashable, Sendable {
    case dns
    case http
    case credential
    case revocation
}

struct DivertKey: Hashable, Sendable {
    var guest: HostAddress
    var port: UInt16
}

struct DivertEntry: Hashable, Sendable {
    var remote: HostAddress
    var remotePort: UInt16
    var kind: DivertKind
    var rule: String?
    var name: DomainName?
    // The guest's flow key's class, which the listener's replies from the Mac's MAC would not tell.
    var remoteIsMac: Bool
}

// Never over lo0, never to the never set or a link-local address (ADR-0153 point 9).
struct UpstreamConnector: Sendable {
    var permits: @Sendable (HostAddress) -> Bool
    var parameters: @Sendable () -> NWParameters

    static let guarded = UpstreamConnector(
        permits: { address in
            if case .v6(let bits) = address, bits.isLinkLocal { return false }
            return !address.isNever
        },
        parameters: {
            let parameters = NWParameters.tcp
            parameters.prohibitedInterfaceTypes = [.loopback]
            return parameters
        })
}

// A listener a family on the Mac's address of the port's network, which takes only the connections its filter
// diverted, and hands each to the DNS stream or the HTTP relay.
final class DivertListeners: @unchecked Sendable {
    private weak var filter: EgressFilter?
    private let generation: Int
    private let queue = DispatchQueue(label: "com.osmates.egress.divert")
    private let listeners: [NWListener]
    // On `queue` only, as every handler's end is.
    private var connections: [ObjectIdentifier: any DivertedConnection] = [:]
    private(set) var isStopped = false

    init?(filter: EgressFilter, network: EgressFilter.Network, generation: Int) {
        self.filter = filter
        self.generation = generation
        var listeners: [(NWListener, Bool)] = []
        let hosts: [(NWEndpoint.Host, Bool)] =
            [
                network.gateway.map { (NWEndpoint.Host($0.description), false) },
                network.gatewayIPv6.map {
                    (NWEndpoint.Host($0.description), true)
                },
            ].compactMap(\.self)
        for (host, ipv6) in hosts {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: host, port: .any)
            parameters.allowLocalEndpointReuse = true
            guard let listener = try? NWListener(using: parameters) else { continue }
            listeners.append((listener, ipv6))
        }
        guard !listeners.isEmpty else { return nil }
        self.listeners = listeners.map(\.0)
        for (listener, ipv6) in listeners {
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, case .ready = state, let port = listener?.port?.rawValue else { return }
                self.filter?.listenerReady(port: port, ipv6: ipv6, generation: self.generation)
            }
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.start(queue: queue)
        }
    }

    // The listeners close, and every connection they took ends at once, before this returns.
    func stop() {
        for listener in listeners { listener.cancel() }
        queue.sync {
            isStopped = true
            let open = connections.values
            connections = [:]
            for connection in open { connection.cancel() }
        }
    }

    private func accept(_ connection: NWConnection) {
        guard !isStopped, let filter, case .hostPort(let host, let port) = connection.endpoint,
            let address = IPAddress(Self.text(of: host)),
            let entry = filter.divertEntry(guest: HostAddress(address), port: port.rawValue)
        else {
            connection.forceCancel()
            return
        }
        let guest = HostAddress(address)
        let handler: any DivertedConnection
        switch entry.kind {
        case .dns:
            handler = DNSStream(connection: connection, filter: filter) { [weak self] id in self?.forget(id) }
        case .http:
            handler = HTTPRelay(
                connection: connection, entry: entry, guest: guest, guestPort: port.rawValue, filter: filter,
                connector: .guarded
            ) { [weak self] id in self?.forget(id) }
        case .credential:
            handler = CredentialRelay(
                connection: connection, entry: entry, guest: guest, guestPort: port.rawValue, filter: filter,
                connector: .guarded
            ) { [weak self] id in self?.forget(id) }
        case .revocation:
            handler = RevocationResponder(connection: connection, filter: filter) { [weak self] id in self?.forget(id) }
        }
        connections[ObjectIdentifier(handler)] = handler
        handler.start(on: queue)
    }

    private func forget(_ id: ObjectIdentifier) {
        queue.async { self.connections[id] = nil }
    }

    static func text(of host: NWEndpoint.Host) -> String {
        switch host {
        case .ipv4(let address): return "\(address)"
        case .ipv6(let address):
            let text = "\(address)"
            return String(text.prefix { $0 != "%" })
        case .name(let name, _): return name
        @unknown default: return ""
        }
    }
}

// A connection a listener took, started on the listener's queue and ended there.
protocol DivertedConnection: AnyObject {
    func start(on queue: DispatchQueue)
    // Ends both ways at once, as at the run's end.
    func cancel()
}

// DNS over TCP from the guest: messages with their two-byte length (RFC 1035 4.2.2), several on a connection, each
// answered in turn; the connection closes after 10 seconds idle (RFC 7766).
final class DNSStream: DivertedConnection, @unchecked Sendable {
    static let idle = DispatchTimeInterval.seconds(10)

    private let connection: NWConnection
    private weak var filter: EgressFilter?
    private let ended: @Sendable (ObjectIdentifier) -> Void
    private var buffer: [UInt8] = []
    private var queue: DispatchQueue?
    private var idleTimer: DispatchWorkItem?

    init(connection: NWConnection, filter: EgressFilter, ended: @escaping @Sendable (ObjectIdentifier) -> Void) {
        self.connection = connection
        self.filter = filter
        self.ended = ended
    }

    func start(on queue: DispatchQueue) {
        self.queue = queue
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.end()
            default: break
            }
        }
        connection.start(queue: queue)
        receive()
    }

    private func receive() {
        armIdle()
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65535) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data { self.buffer += data }
            self.answerWhole()
            if isComplete || error != nil {
                self.connection.cancel()
            } else {
                self.receive()
            }
        }
    }

    private func answerWhole() {
        while buffer.count >= 2 {
            let length = Int(buffer[0]) << 8 | Int(buffer[1])
            guard buffer.count >= 2 + length else { return }
            let message = Array(buffer[2..<(2 + length)])
            buffer.removeFirst(2 + length)
            filter?.answerStream(message) { [connection] answer in
                let framed = [UInt8(answer.count >> 8 & 0xFF), UInt8(answer.count & 0xFF)] + answer
                connection.send(content: Data(framed), completion: .idempotent)
            }
        }
    }

    private func armIdle() {
        idleTimer?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.connection.cancel() }
        idleTimer = item
        queue?.asyncAfter(deadline: .now() + Self.idle, execute: item)
    }

    func cancel() {
        idleTimer?.cancel()
        connection.forceCancel()
    }

    private func end() {
        idleTimer?.cancel()
        ended(ObjectIdentifier(self))
    }
}

// A diverted port-80 connection under a name rule (ADR-0086 decision 11): every request's origin is checked, the
// upstream connection to the address the guest asked opens only after the first passes, and responses come back
// untouched. A refusal resets both ways.
final class HTTPRelay: DivertedConnection, @unchecked Sendable {
    private let guestConnection: NWConnection
    private var upstream: NWConnection?
    private let entry: DivertEntry
    private let guest: HostAddress
    private let guestPort: UInt16
    private weak var filter: EgressFilter?
    private let connector: UpstreamConnector
    private let ended: @Sendable (ObjectIdentifier) -> Void
    private var stream = HTTPRequestStream()
    private var queue: DispatchQueue?
    // Bytes the relay has read and not yet sent: they wait while a request is checked.
    private var waiting: [HTTPRequestStream.Event] = []
    private var checking = false
    private var isEnded = false
    // The guest is read again only once the server's connection took what it gave, so a slow server holds the guest
    // back instead of the worker's memory.
    private var readingGuest = false
    private var unsent = 0
    private var guestFinished = false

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
        // Refused before the guest's first byte is read.
        guard connector.permits(entry.remote) else { return end(reset: true) }
        readGuest()
    }

    private func readGuest() {
        readingGuest = true
        guestConnection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
            [weak self] data, _, isComplete, error in
            guard let self, !self.isEnded else { return }
            self.readingGuest = false
            if let data, !data.isEmpty {
                do {
                    self.waiting += try self.stream.feed([UInt8](data))
                } catch {
                    return self.end(reset: true)
                }
            }
            if isComplete || error != nil {
                self.guestFinished = true
            }
            self.proceed()
        }
    }

    // Requests go in order: one waits for its check before its bytes and the ones after it move.
    private func proceed() {
        while !checking, !waiting.isEmpty {
            let event = waiting.removeFirst()
            switch event {
            case .request(let origin, _):
                checking = true
                filter?.checkRequest(origin: origin, entry: entry, guest: guest, port: guestPort) {
                    [weak self] passes in
                    guard let self else { return }
                    self.queue?.async {
                        guard !self.isEnded else { return }
                        self.checking = false
                        guard passes else { return self.end(reset: true) }
                        self.openUpstream()
                        self.proceed()
                    }
                }
            case .bytes(let bytes):
                guard let upstream else { continue }
                unsent += 1
                upstream.send(
                    content: Data(bytes),
                    completion: .contentProcessed { [weak self] _ in
                        guard let self, !self.isEnded else { return }
                        self.unsent -= 1
                        self.proceed()
                    })
            }
        }
        guard !checking, waiting.isEmpty, unsent == 0, !readingGuest else { return }
        guard guestFinished else { return readGuest() }
        guard let upstream else { return end(reset: false) }
        upstream.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
    }

    private func openUpstream() {
        guard upstream == nil, let queue else { return }
        let host = NWEndpoint.Host(entry.remote.description)
        guard let port = NWEndpoint.Port(rawValue: entry.remotePort) else { return end(reset: true) }
        let connection = NWConnection(host: host, port: port, using: connector.parameters())
        upstream = connection
        // A connection closed both ways fails too ("irrecoverably closed") while its last bytes wait to be read, so the
        // server's reads decide: its end closes the guest's side, its error resets it. A refused connection waits for
        // another path instead, and a read asked for once it waits never ends, so the wait resets the guest.
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled: self?.end(reset: false)
            case .waiting: self?.end(reset: true)
            default: break
            }
        }
        connection.start(queue: queue)
        readUpstream(connection)
    }

    // The server is read again once the guest's connection took what it sent.
    private func readUpstream(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, !self.isEnded else { return }
            guard error == nil else { return self.end(reset: true) }
            guard let data, !data.isEmpty else {
                return isComplete ? self.finishGuest() : self.readUpstream(connection)
            }
            self.guestConnection.send(
                content: data,
                completion: .contentProcessed { [weak self] _ in
                    guard let self, !self.isEnded else { return }
                    if isComplete {
                        self.finishGuest()
                    } else {
                        self.readUpstream(connection)
                    }
                })
        }
    }

    private func finishGuest() {
        guestConnection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
    }

    func cancel() {
        end(reset: true)
    }

    private func end(reset: Bool) {
        guard !isEnded else { return }
        isEnded = true
        if reset {
            guestConnection.forceCancel()
            upstream?.forceCancel()
        } else {
            guestConnection.cancel()
            upstream?.cancel()
        }
        ended(ObjectIdentifier(self))
    }
}
