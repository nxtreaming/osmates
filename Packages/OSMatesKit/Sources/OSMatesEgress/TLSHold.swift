import Foundation

// A TLS ClientHello's `server_name` (RFC 8446 4.1.2, RFC 6066 3), read across records (RFC 8446 5.1) from the first
// bytes a guest sends on port 443. The outer name decides; an encrypted_client_hello extension is noted (RFC 9849).
enum TLSClientHello {
    enum Reading: Hashable, Sendable {
        case needMore
        case hello(serverName: String?, encrypted: Bool)
        case notHello
    }

    static let maximum = 16 * 1024

    static func read(_ bytes: [UInt8]) -> Reading {
        var handshake: [UInt8] = []
        var cursor = 0
        // Records of type 22 until the handshake message is whole.
        while true {
            guard cursor + 5 <= bytes.count else { return bytes.count >= maximum ? .notHello : .needMore }
            guard bytes[cursor] == 22, bytes[cursor + 1] == 3 else { return .notHello }
            let length = Int(bytes[cursor + 3]) << 8 | Int(bytes[cursor + 4])
            guard length > 0, length <= 16384 + 256 else { return .notHello }
            let end = cursor + 5 + length
            guard end <= bytes.count else {
                handshake += bytes[(cursor + 5)...]
                return handshakeIsShort(handshake) ? (bytes.count >= maximum ? .notHello : .needMore) : parse(handshake)
            }
            handshake += bytes[(cursor + 5)..<end]
            cursor = end
            if !handshakeIsShort(handshake) { return parse(handshake) }
        }
    }

    private static func handshakeIsShort(_ handshake: [UInt8]) -> Bool {
        guard handshake.count >= 4 else { return true }
        let length = Int(handshake[1]) << 16 | Int(handshake[2]) << 8 | Int(handshake[3])
        return handshake.count < 4 + length
    }

    private static func parse(_ handshake: [UInt8]) -> Reading {
        guard handshake.first == 1 else { return .notHello }
        let length = Int(handshake[1]) << 16 | Int(handshake[2]) << 8 | Int(handshake[3])
        guard length <= maximum else { return .notHello }
        let message = Array(handshake[4..<(4 + length)])
        var reader = Reader(bytes: message)
        guard reader.skip(2 + 32), let session = reader.u8(), reader.skip(Int(session)),
            let suites = reader.u16(), reader.skip(Int(suites)), let compression = reader.u8(),
            reader.skip(Int(compression))
        else { return .notHello }
        // A hello may end without extensions.
        guard reader.remaining > 0 else { return .hello(serverName: nil, encrypted: false) }
        guard let extensionsLength = reader.u16(), Int(extensionsLength) == reader.remaining else { return .notHello }
        var serverName: String?
        var encrypted = false
        var seen: Set<UInt16> = []
        while reader.remaining > 0 {
            guard let type = reader.u16(), let size = reader.u16(), let body = reader.take(Int(size)) else {
                return .notHello
            }
            // RFC 8446 4.2: no extension twice.
            guard seen.insert(type).inserted else { return .notHello }
            switch type {
            case 0:
                guard let name = hostName(body) else { return .notHello }
                serverName = name
            case 0xFE0D:
                encrypted = true
            default:
                break
            }
        }
        return .hello(serverName: serverName, encrypted: encrypted)
    }

    // The list's host_name, ASCII, without a trailing dot (RFC 6066 3).
    private static func hostName(_ body: [UInt8]) -> String? {
        var reader = Reader(bytes: body)
        guard let listLength = reader.u16(), Int(listLength) == reader.remaining else { return nil }
        while reader.remaining > 0 {
            guard let type = reader.u8(), let length = reader.u16(), let name = reader.take(Int(length)) else {
                return nil
            }
            if type == 0 {
                guard !name.isEmpty, name.count <= 255, name.allSatisfy({ $0 > 0x20 && $0 < 0x7F }) else { return nil }
                return String(decoding: name, as: UTF8.self)
            }
        }
        return nil
    }

    struct Reader {
        let bytes: [UInt8]
        var position = 0

        var remaining: Int { bytes.count - position }

        mutating func u8() -> UInt8? {
            guard position < bytes.count else { return nil }
            defer { position += 1 }
            return bytes[position]
        }

        mutating func u16() -> UInt16? {
            guard position + 2 <= bytes.count else { return nil }
            defer { position += 2 }
            return UInt16(bytes[position]) << 8 | UInt16(bytes[position + 1])
        }

        mutating func skip(_ count: Int) -> Bool {
            guard count >= 0, position + count <= bytes.count else { return false }
            position += count
            return true
        }

        mutating func take(_ count: Int) -> [UInt8]? {
            guard count >= 0, position + count <= bytes.count else { return nil }
            defer { position += count }
            return Array(bytes[position..<position + count])
        }
    }
}

// The first client bytes of a flow held on 443, in sequence order, until the hello decides: at most 16 KiB in 64
// segments and 10 seconds a flow. Once let through, the bytes stay until the server acknowledges them, and a
// retransmission that carries other bytes over them is dropped (ADR-0086 decision 11).
struct TLSHold: Sendable {
    static let limit = 16 * 1024
    static let frameLimit = 64
    static let wait = Duration.seconds(10)

    // The guest's initial sequence number plus one: the first data byte.
    let start: UInt32
    private(set) var bytes: [UInt8] = []
    // Frames as the guest sent them, in arrival order, sent on as they are once the hello passes.
    private(set) var frames: [[UInt8]] = []
    // The memory the hold takes, its bytes and its frames, which a machine's budget counts.
    private(set) var stored = 0
    let since: UInt64

    init(start: UInt32, since: UInt64) {
        self.start = start
        self.since = since
    }

    enum Taken: Hashable, Sendable {
        case added
        case repeated
        // Bytes that differ from what is held, or a gap: the flow is refused.
        case conflicting
        case tooLarge
    }

    // A segment's data at `sequence`. In order data extends the hold; a retransmission must match it.
    mutating func take(_ data: UnsafeRawBufferPointer, at sequence: UInt32, frame: UnsafeRawBufferPointer) -> Taken {
        let offset = Int(Int32(bitPattern: sequence &- start))
        guard offset >= 0, offset <= bytes.count else { return .conflicting }
        let overlap = min(bytes.count - offset, data.count)
        for index in 0..<overlap where bytes[offset + index] != data[index] {
            return .conflicting
        }
        guard data.count > overlap else { return .repeated }
        guard offset + data.count <= Self.limit, frames.count < Self.frameLimit else { return .tooLarge }
        bytes += data[overlap...]
        frames.append(Array(frame))
        stored += data.count - overlap + frame.count
        return .added
    }

    // Whether a segment over held bytes carries the same bytes, once the hold passed.
    func matches(_ data: UnsafeRawBufferPointer, at sequence: UInt32) -> Bool {
        let offset = Int(Int32(bitPattern: sequence &- start))
        guard offset >= 0 else { return true }
        let overlap = max(0, min(bytes.count - offset, data.count))
        for index in 0..<overlap where bytes[offset + index] != data[index] {
            return false
        }
        return true
    }

    var end: UInt32 { start &+ UInt32(bytes.count) }
}
