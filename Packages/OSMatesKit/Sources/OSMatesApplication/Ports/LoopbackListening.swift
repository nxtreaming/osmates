import Foundation
import OSMatesDomain

// The Mac's sockets of a machine's port forwards, in its worker (ADR-0084).
public protocol LoopbackListening: Sendable {
    // Both 127.0.0.1 and ::1, or neither; `probing` rebinds a port that only TIME_WAIT holds.
    func listenForStreams(on port: UInt16, probing: Bool) async throws(LoopbackListenError) -> any StreamListener
    func listenForDatagrams(on port: UInt16) async throws(LoopbackListenError) -> any DatagramListener
}

public protocol StreamListener: Sendable {
    var connections: AsyncStream<any HostStream> { get }
    // Returns once both sockets are closed, so that the port binds again at once; the streams already accepted stay.
    func stop() async
}

public protocol DatagramListener: Sendable {
    var datagrams: AsyncStream<HostDatagram> { get }
    func send(_ data: Data, to peer: HostPeer) async throws
    // Returns once both sockets are closed.
    func stop() async
}

// A connected stream: a socket a forward accepted, or the worker's end of a socket pair.
public protocol HostStream: Sendable {
    var peer: HostPeer { get }
    // Nil at the peer's end of writing.
    func read(upTo count: Int) async throws -> Data?
    func write(_ data: Data) async throws
    func finishWriting() async
    // A reset makes the peer's next read fail, rather than end.
    func close(reset: Bool)
}

public struct HostPeer: Hashable, Sendable, CustomStringConvertible {
    public var address: IPAddress
    public var port: UInt16

    public init(address: IPAddress, port: UInt16) {
        self.address = address
        self.port = port
    }

    // A guest's frame to [::1] reaches the Mac's stack, so only 127.0.0.0/8 and ::1 are the Mac's own (ADR-0084).
    public var isLoopback: Bool {
        address.isLoopback
    }

    public var description: String {
        switch address {
        case .ipv4(let address): "\(address):\(port)"
        case .ipv6(let address): "[\(address)]:\(port)"
        }
    }

    // The end of a socket pair, which no address names.
    public static let local = HostPeer(address: .ipv4(IPv4Address(0x7F00_0001)), port: 0)
}

public struct HostDatagram: Sendable {
    public var data: Data
    public var peer: HostPeer

    public init(data: Data, peer: HostPeer) {
        self.data = data
        self.peer = peer
    }
}

public enum LoopbackListenError: Error, Equatable, Sendable {
    // `address` is as people write it: 127.0.0.1:8080 or [::1]:8080.
    case inUse(address: String)
    case denied(address: String)
    case failed(address: String, reason: String)

    public var address: String {
        switch self {
        case .inUse(let address), .denied(let address), .failed(let address, _): address
        }
    }
}
