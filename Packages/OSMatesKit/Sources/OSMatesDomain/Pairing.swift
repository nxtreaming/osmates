import CryptoKit
import Foundation

// 32 random bytes, as 64 lowercase hexadecimal digits on the wire; never recorded (ADR-0151 point 4).
public struct PairingNonce: Hashable, Sendable, Codable {
    public let bytes: Data

    public init?(bytes: Data) {
        guard bytes.count == 32 else { return nil }
        self.bytes = bytes
    }

    public static func make() -> PairingNonce {
        var generator = SystemRandomNumberGenerator()
        return make(using: &generator)
    }

    public static func make(using generator: inout some RandomNumberGenerator) -> PairingNonce {
        PairingNonce(unchecked: Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
    }

    private init(unchecked bytes: Data) {
        self.bytes = bytes
    }

    // SHA-256 of the nonce, which the client sends before it sees the host's.
    public var commitment: PairingCommitment {
        PairingCommitment(unchecked: Data(SHA256.hash(data: bytes)))
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let bytes = Data(hex: text, count: 32), let nonce = PairingNonce(bytes: bytes) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "not 32 bytes in hexadecimal")
        }
        self = nonce
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(bytes.hexText)
    }
}

public struct PairingCommitment: Hashable, Sendable, Codable {
    public let bytes: Data

    fileprivate init(unchecked bytes: Data) {
        self.bytes = bytes
    }

    // Compared in constant time: a commitment is a digest, so where two differ tells nothing.
    public func opens(with nonce: PairingNonce) -> Bool {
        let other = nonce.commitment.bytes
        guard other.count == bytes.count else { return false }
        return zip(bytes, other).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let bytes = Data(hex: text, count: 32) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "not 32 bytes in hexadecimal")
        }
        self.bytes = bytes
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(bytes.hexText)
    }
}

// The commitment leaves a party in between a 1 in a million chance to match the code (ADR-0151 point 4).
public enum PairingCode {
    public static let label = Data("osmates-pair-1".utf8)
    public static let digits = 6

    public static func make(hostSPKI: Data, clientSPKI: Data, clientNonce: PairingNonce, hostNonce: PairingNonce)
        -> String
    {
        let digest = Data(SHA256.hash(data: label + hostSPKI + clientSPKI + clientNonce.bytes + hostNonce.bytes))
        let value = digest.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return String(format: "%06llu", value % 1_000_000)
    }

    // Spaces and a hyphen the person types between the digits are left out.
    public static func typed(_ text: String) -> String? {
        let kept = text.filter { $0 != " " && $0 != "-" }
        guard kept.count == digits, kept.isASCIIDigits() else { return nil }
        return kept
    }

    // In constant time.
    public static func matches(_ typed: String, _ code: String) -> Bool {
        let left = Array(typed.utf8)
        let right = Array(code.utf8)
        guard left.count == right.count else { return false }
        return zip(left, right).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

// The window Pair a Mac... opens on the host: 5 minutes, 5 tries, one Mac at a time.
public struct PairingWindow: Hashable, Sendable {
    public static let length: TimeInterval = 5 * 60
    public static let tries = 5

    public let opened: Date
    public var expires: Date { opened.addingTimeInterval(Self.length) }
    public private(set) var triesLeft = PairingWindow.tries
    // The Mac that connected and showed its code; nil while the window waits for one.
    public private(set) var asking: PairingAsk?
    public private(set) var ended: PairingEnd?

    public init(opened: Date) {
        self.opened = opened
    }

    public enum Typed: Hashable, Sendable {
        case paired(PairingAsk)
        case wrong(triesLeft: Int)
        case ended(PairingEnd)
    }

    public func isOpen(at now: Date) -> Bool {
        ended == nil && now < expires
    }

    // One Mac asks at a time; a second waits for no one and is refused.
    public mutating func ask(_ ask: PairingAsk, at now: Date) -> Bool {
        guard isOpen(at: now), asking == nil else { return false }
        asking = ask
        return true
    }

    // The Mac that asked went before the person typed: the window waits for the next.
    public mutating func asked(_ fingerprint: DeviceFingerprint) {
        if asking?.fingerprint == fingerprint {
            asking = nil
        }
    }

    public mutating func type(_ text: String, at now: Date) -> Typed {
        if let ended { return .ended(ended) }
        guard now < expires else {
            ended = .expired
            return .ended(.expired)
        }
        guard let asking else { return .ended(.nobodyAsked) }
        guard let code = PairingCode.typed(text), PairingCode.matches(code, asking.code) else {
            triesLeft -= 1
            guard triesLeft > 0 else {
                ended = .tooManyTries
                return .ended(.tooManyTries)
            }
            return .wrong(triesLeft: triesLeft)
        }
        ended = .paired
        return .paired(asking)
    }

    public mutating func close() {
        if ended == nil {
            ended = .closed
        }
    }

    public mutating func expire(at now: Date) {
        if ended == nil, now >= expires {
            ended = .expired
        }
    }
}

public enum PairingEnd: String, Codable, Hashable, Sendable, CaseIterable {
    case paired
    case tooManyTries
    case expired
    case closed
    // A code was typed while no Mac had connected.
    case nobodyAsked
    // Another Mac waits for its code to be typed.
    case busy

    public var reason: String {
        switch self {
        case .paired: "The Mac is paired."
        case .tooManyTries: "The code was wrong 5 times, so the window closed. Open it again to try once more."
        case .expired: "Nobody paired within 5 minutes, so the window closed."
        case .closed: "The window was closed."
        case .nobodyAsked:
            "No Mac has connected yet: on the other Mac, choose Connect to a Mac... in Settings > Remote and pick "
                + "this Mac first."
        case .busy: "Another Mac is pairing with this one. Try again once it is done."
        }
    }
}

// The Mac that connected inside the window: its name, its key, and the code both Macs show.
public struct PairingAsk: Codable, Hashable, Sendable {
    public var name: String
    public var fingerprint: DeviceFingerprint
    // Compared in osmatesd and never recorded or shown here: the person types what the other Mac shows.
    public var code: String

    public init(name: String, fingerprint: DeviceFingerprint, code: String) {
        self.name = name
        self.fingerprint = fingerprint
        self.code = code
    }
}

// What the app and `osmates remote pair` show of the window; the code never.
public struct PairingStatus: Codable, Hashable, Sendable {
    public var open: Bool
    public var expires: Date?
    public var triesLeft: Int
    // The Mac that waits for its code to be typed here.
    public var askingName: String?
    public var askingFingerprint: DeviceFingerprint?
    public var paired: PairedMac?
    public var ended: PairingEnd?
    // Moves on with every change, which a follower waits past.
    public var sequence: UInt64

    public init(
        open: Bool, expires: Date? = nil, triesLeft: Int = PairingWindow.tries, askingName: String? = nil,
        askingFingerprint: DeviceFingerprint? = nil, paired: PairedMac? = nil, ended: PairingEnd? = nil,
        sequence: UInt64 = 0
    ) {
        self.open = open
        self.expires = expires
        self.triesLeft = triesLeft
        self.askingName = askingName
        self.askingFingerprint = askingFingerprint
        self.paired = paired
        self.ended = ended
        self.sequence = sequence
    }
}

// osmatesd's answer to the helper's ask, once the person typed the code or the window ended.
public enum PairingAnswer: Codable, Hashable, Sendable {
    case paired(PairedMac)
    case refused(PairingEnd)
}

// Typed on the host: the code the other Mac shows.
public enum PairingTyped: Codable, Hashable, Sendable {
    case paired(PairedMac)
    case wrong(triesLeft: Int)
    case ended(PairingEnd)
}

extension Data {
    // Lowercase hexadecimal, two digits a byte.
    public var hexText: String {
        map { String(format: "%02x", $0) }.joined()
    }

    public init?(hex text: String, count: Int) {
        guard text.isASCIIHex(count: count * 2, allowingUppercase: false) else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(count)
        var index = text.utf8.startIndex
        while index < text.utf8.endIndex {
            let next = text.utf8.index(index, offsetBy: 2)
            guard let digits = String(text.utf8[index..<next]), let byte = UInt8(digits, radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}
