import Foundation

// A credential granted to one machine, which its configuration keeps; one per credential (ADR-0160).
public struct CredentialGrant: Codable, Hashable, Sendable {
    public var credential: CredentialID
    // Not secret: what the guest holds in the value's place, the same through renewals and new after a revoke.
    public var placeholder: String
    public var grantedAt: Date
    public var expiry: CredentialExpiry
    // A clone of the machine keeps it, whoever makes the clone.
    public var includesClones: Bool
    // An ended grant stays until it is revoked, so that a request with its placeholder is told why it is refused.
    public var ended: CredentialGrantEnd?

    public init(
        credential: CredentialID, placeholder: String = CredentialPlaceholder.make(), grantedAt: Date = .now,
        expiry: CredentialExpiry, includesClones: Bool = false, ended: CredentialGrantEnd? = nil
    ) {
        self.credential = credential
        self.placeholder = placeholder
        self.grantedAt = Credential.wholeSeconds(grantedAt)
        self.expiry = expiry
        self.includesClones = includesClones
        self.ended = ended
    }

    public func isActive(at date: Date) -> Bool {
        guard ended == nil else { return false }
        if case .at(let end) = expiry { return date < end }
        return true
    }

    // Granting again keeps the placeholder the guest may have written down.
    public func renewed(at date: Date, expiry: CredentialExpiry, includesClones: Bool) -> CredentialGrant {
        CredentialGrant(
            credential: credential, placeholder: placeholder, grantedAt: date, expiry: expiry,
            includesClones: includesClones)
    }

    public func validate() throws(CredentialError) {
        guard CredentialPlaceholder.isValid(placeholder) else { throw .invalidPlaceholder(placeholder) }
        if case .at(let end) = expiry {
            guard end > grantedAt, end.timeIntervalSince(grantedAt) <= CredentialExpiry.longest.timeInterval else {
                throw .invalidExpiry(CredentialExpiry.bounds)
            }
        }
    }
}

public enum CredentialExpiry: Codable, Hashable, Sendable, CustomStringConvertible {
    case at(Date)
    // When the machine stops; a suspension keeps it.
    case machineStop
    case never

    public static let standard = Duration.seconds(24 * 60 * 60)
    public static let shortest = Duration.seconds(60)
    public static let longest = Duration.seconds(30 * 24 * 60 * 60)

    static let bounds = "A grant lasts 1 minute to 30 days, until the machine stops, or until it is revoked."

    // `duration` from `date`, in whole seconds as config.json keeps them.
    public static func after(_ duration: Duration, from date: Date) throws(CredentialError) -> CredentialExpiry {
        guard duration >= shortest, duration <= longest else { throw .invalidExpiry(bounds) }
        return .at(Credential.wholeSeconds(date).addingTimeInterval(duration.timeInterval.rounded(.down)))
    }

    public var description: String {
        switch self {
        case .at(let date): "until \(date.formatted(.iso8601))"
        case .machineStop: "until the machine stops"
        case .never: "until revoked"
        }
    }
}

// When and why a grant ended; a revoke removes the grant instead.
public struct CredentialGrantEnd: Codable, Hashable, Sendable {
    public enum Reason: String, Codable, Hashable, Sendable, CaseIterable {
        case expired
        case machineStopped
    }

    public var at: Date
    public var reason: Reason

    public init(at: Date, reason: Reason) {
        self.at = Credential.wholeSeconds(at)
        self.reason = reason
    }
}

// `osm_` and 32 lower-case base32 characters (RFC 4648 6), 160 random bits.
public enum CredentialPlaceholder {
    public static let prefix = "osm_"
    static let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567".utf8)
    static let randomBytes = 20
    public static let length = prefix.utf8.count + randomBytes * 8 / 5

    public static func make() -> String {
        var generator = SystemRandomNumberGenerator()
        return make(using: &generator)
    }

    // 20 bytes are 160 bits, 32 characters of five bits with none left over.
    public static func make(using generator: inout some RandomNumberGenerator) -> String {
        var characters: [UInt8] = []
        var buffer = 0
        var bits = 0
        for _ in 0..<randomBytes {
            buffer = (buffer << 8) | Int(UInt8.random(in: .min ... .max, using: &generator))
            bits += 8
            while bits >= 5 {
                characters.append(alphabet[(buffer >> (bits - 5)) & 31])
                bits -= 5
            }
            buffer &= (1 << bits) - 1
        }
        return prefix + String(decoding: characters, as: UTF8.self)
    }

    public static func isValid(_ text: some StringProtocol) -> Bool {
        let bytes = Array(text.utf8)
        return bytes.count == length && text.hasPrefix(prefix)
            && bytes.dropFirst(prefix.utf8.count).allSatisfy(alphabet.contains)
    }
}

// A machine's event for a grant osmatesd made, renewed, revoked or ended, by the credential's name.
public struct CredentialEvent: Codable, Hashable, Sendable, CustomStringConvertible {
    public enum Change: String, Codable, Hashable, Sendable, CaseIterable {
        case granted, renewed, revoked, ended
    }

    public var credential: String
    public var change: Change
    public var reason: CredentialGrantEnd.Reason?

    public init(credential: String, change: Change, reason: CredentialGrantEnd.Reason? = nil) {
        self.credential = credential
        self.change = change
        self.reason = reason
    }

    public var description: String {
        switch (change, reason) {
        case (.ended, .expired?): "credential \(credential)'s grant expired"
        case (.ended, .machineStopped?): "credential \(credential)'s grant ended as the machine stopped"
        default: "credential \(credential) \(change.rawValue)"
        }
    }
}
