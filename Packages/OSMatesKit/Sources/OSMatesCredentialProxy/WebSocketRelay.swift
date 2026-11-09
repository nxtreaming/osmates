import Foundation
import OSMatesDomain

// The service's side of a WebSocket the proxy relays (RFC 6455): frames read as they come, each message's payload
// scanned across its frames and framed again, since a replacement changes its length. An intermediary may change a
// message's fragmentation when no extension is in use (RFC 6455 5.4), and the proxy offers none. The guest's frames go
// on untouched.
public struct WebSocketScanner: Sendable {
    public enum Failure: Error, Hashable, Sendable, CustomStringConvertible {
        case masked
        case reservedBits
        case unknownOpcode(UInt8)
        case fragmentedControl
        case controlTooLong
        case continuationWithoutMessage
        case messageInMessage
        case lengthNotMinimal
        case lengthTooLarge

        public var description: String {
            switch self {
            case .masked: "The service sent a masked frame."
            case .reservedBits: "The service set a reserved bit without an extension."
            case .unknownOpcode(let opcode): "The service sent opcode \(opcode)."
            case .fragmentedControl: "The service fragmented a control frame."
            case .controlTooLong: "The service sent a control frame over 125 bytes."
            case .continuationWithoutMessage: "The service continued no message."
            case .messageInMessage: "The service began a message inside another."
            case .lengthNotMinimal: "The service encoded a frame's length in more bytes than it needs."
            case .lengthTooLarge: "The service's frame length sets its top bit."
            }
        }
    }

    private struct Header {
        var fin: Bool
        var opcode: UInt8
        var length: UInt64
    }

    private let patterns: [CredentialSubstitution.ResponsePattern]
    private var pending: [UInt8] = []
    private var frame: Header?
    private var remaining: UInt64 = 0
    // The message under way: its scanner, and whether its first frame went out.
    private var message: ValueScanner?
    private var messageOpcode: UInt8 = 0
    private var messageStarted = false
    // What the current data frame scanned and has not framed yet, framed at its end or the read's.
    private var unsent: [UInt8] = []
    private var control: [UInt8] = []
    public private(set) var replacements = 0

    public init(patterns: [CredentialSubstitution.ResponsePattern]) {
        self.patterns = patterns
    }

    // The frames the guest gets for what the service sent.
    public mutating func feed(_ bytes: [UInt8]) throws(Failure) -> [UInt8] {
        var input = bytes[...]
        var output: [UInt8] = []
        while true {
            guard let current = frame else {
                pending += input
                input = []
                guard let (header, used) = try Self.header(pending) else { return output }
                pending.removeFirst(used)
                input = pending[...]
                pending = []
                try begin(header, output: &output)
                continue
            }
            let taken = input.prefix(Int(min(remaining, UInt64(input.count))))
            input = input.dropFirst(taken.count)
            remaining -= UInt64(taken.count)
            if current.opcode >= 8 {
                control += taken
            } else if !taken.isEmpty, var scanner = message {
                unsent += scanner.feed(taken)
                message = scanner
            }
            guard remaining == 0 else {
                emit(unsent, final: false, output: &output)
                unsent = []
                return output
            }
            end(current, output: &output)
            if input.isEmpty { return output }
        }
    }

    private mutating func begin(_ header: Header, output: inout [UInt8]) throws(Failure) {
        frame = header
        remaining = header.length
        switch header.opcode {
        case 0:
            guard message != nil else { throw .continuationWithoutMessage }
        case 1, 2:
            guard message == nil else { throw .messageInMessage }
            message = ValueScanner(patterns)
            messageOpcode = header.opcode
            messageStarted = false
        default:
            control = []
        }
        if remaining == 0 { end(header, output: &output) }
    }

    private mutating func end(_ header: Header, output: inout [UInt8]) {
        frame = nil
        if header.opcode >= 8 {
            output += Self.frame(fin: true, opcode: header.opcode, payload: scannedControl(header.opcode))
            return
        }
        defer { unsent = [] }
        guard header.fin, var scanner = message else {
            emit(unsent, final: false, output: &output)
            return
        }
        let rest = scanner.finish()
        replacements += scanner.replacements
        message = nil
        emit(unsent + rest, final: true, output: &output)
    }

    // A control frame's payload whole, at most 125 bytes: a close keeps its code if its reason no longer fits, a
    // ping or pong its payload only if it does.
    private mutating func scannedControl(_ opcode: UInt8) -> [UInt8] {
        var scanner = ValueScanner(patterns)
        let scanned = scanner.whole(control)
        replacements += scanner.replacements
        guard scanned.count > 125 else { return scanned }
        return opcode == 8 ? Array(control.prefix(2)) : []
    }

    private mutating func emit(_ payload: [UInt8], final: Bool, output: inout [UInt8]) {
        guard final || !payload.isEmpty else { return }
        output += Self.frame(fin: final, opcode: messageStarted ? 0 : messageOpcode, payload: payload)
        messageStarted = true
    }

    // RFC 6455 5.2: a frame's header, or nil while it has not all come.
    private static func header(_ bytes: [UInt8]) throws(Failure) -> (Header, Int)? {
        guard bytes.count >= 2 else { return nil }
        let first = bytes[0]
        let second = bytes[1]
        guard first & 0x70 == 0 else { throw .reservedBits }
        guard second & 0x80 == 0 else { throw .masked }
        let opcode = first & 0x0F
        guard [0, 1, 2, 8, 9, 10].contains(opcode) else { throw .unknownOpcode(opcode) }
        let fin = first & 0x80 != 0
        var length = UInt64(second & 0x7F)
        var used = 2
        if length == 126 {
            guard bytes.count >= 4 else { return nil }
            length = UInt64(bytes[2]) << 8 | UInt64(bytes[3])
            guard length >= 126 else { throw .lengthNotMinimal }
            used = 4
        } else if length == 127 {
            guard bytes.count >= 10 else { return nil }
            length = bytes[2..<10].reduce(0) { $0 << 8 | UInt64($1) }
            guard length >> 63 == 0 else { throw .lengthTooLarge }
            guard length > 0xFFFF else { throw .lengthNotMinimal }
            used = 10
        }
        if opcode >= 8 {
            guard fin else { throw .fragmentedControl }
            guard length <= 125 else { throw .controlTooLong }
        }
        return (Header(fin: fin, opcode: opcode, length: length), used)
    }

    // An unmasked frame, as a server sends one.
    static func frame(fin: Bool, opcode: UInt8, payload: [UInt8]) -> [UInt8] {
        var bytes: [UInt8] = [(fin ? 0x80 : 0) | opcode]
        switch payload.count {
        case 0...125:
            bytes.append(UInt8(payload.count))
        case 126...0xFFFF:
            bytes += [126, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)]
        default:
            bytes.append(127)
            bytes += (0..<8).reversed().map { UInt8(UInt64(payload.count) >> (UInt64($0) * 8) & 0xFF) }
        }
        return bytes + payload
    }
}
