import Foundation

// Like ADR-0071's programs, the host picks the id and sends and reads at offsets (ADR-0084).
public struct GuestTunnelRequest: Hashable, Sendable {
    public var id: String
    public var again: Bool
    public var transport: ForwardTransport
    public var target: ForwardTarget
    public var port: UInt16
    public var timeout: Duration

    public init(
        id: String, again: Bool = false, transport: ForwardTransport, target: ForwardTarget, port: UInt16,
        timeout: Duration = GuestTunnelLimits.connectTimeout
    ) {
        self.id = id
        self.again = again
        self.transport = transport
        self.target = target
        self.port = port
        self.timeout = timeout
    }

    public static func newID() -> String {
        var generator = SystemRandomNumberGenerator()
        return String(format: "%016llx", generator.next() as UInt64)
    }

    public static func isID(_ text: String) -> Bool {
        text.utf8.count == 16 && text.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }
}

public enum GuestTunnelLimits {
    public static let maximumChunk = 512 * 1024
    public static let maximumWait = Duration.seconds(10)
    // The agent queues and holds this much a tunnel; a read that asks for room answers once the queue takes `roomMark`.
    public static let maximumQueued = 1 << 20
    public static let roomMark = 256 * 1024
    public static let connectTimeout = Duration.seconds(3)
    public static let connectTimeouts = Duration.milliseconds(100)...Duration.seconds(10)
    public static let idle = Duration.seconds(2 * 60)
}

public enum GuestTunnelEnd: Hashable, Sendable {
    case eof
    case reset
    // A UDP tunnel's datagram met a closed port in the guest.
    case refused
    case failed(String)
}

// What a send left: the bytes taken in all, and the room in the agent's queue after it.
public struct GuestTunnelTaken: Hashable, Sendable {
    public var taken: UInt64
    public var room: Int

    public init(taken: UInt64, room: Int) {
        self.taken = taken
        self.room = room
    }
}

public struct GuestTunnelChunk: Hashable, Sendable {
    public var data: Data
    public var offset: UInt64
    public var taken: UInt64
    public var room: Int
    public var end: GuestTunnelEnd?
    public var dropped: UInt64

    public init(
        data: Data, offset: UInt64, taken: UInt64, room: Int, end: GuestTunnelEnd? = nil, dropped: UInt64 = 0
    ) {
        self.data = data
        self.offset = offset
        self.taken = taken
        self.room = room
        self.end = end
        self.dropped = dropped
    }
}

public enum GuestConnectFailure: String, Codable, Hashable, Sendable {
    case refused
    case timedOut
    case unreachable
    case notThisGuest
}

// Each datagram after its length as two big-endian bytes.
public enum GuestTunnelFrames {
    // The largest payload to 127.0.0.1: IPv4's Total Length (RFC 791) less the IPv4 and UDP headers.
    public static let maximumDatagram = 65_507
    public static let header = 2
    public static let maximumFrame = header + maximumDatagram

    public static func frame(_ datagram: Data) -> Data {
        precondition(datagram.count <= maximumDatagram)
        var frame = Data([UInt8(datagram.count >> 8), UInt8(datagram.count & 0xFF)])
        frame.append(datagram)
        return frame
    }

    public static func split(_ data: Data) -> [Data]? {
        var datagrams: [Data] = []
        var at = data.startIndex
        while at < data.endIndex {
            guard data.endIndex - at >= header else { return nil }
            let length = Int(data[at]) << 8 | Int(data[at + 1])
            let start = at + header
            guard length <= maximumDatagram, data.endIndex - start >= length else { return nil }
            datagrams.append(Data(data[start..<start + length]))
            at = start + length
        }
        return datagrams
    }
}
