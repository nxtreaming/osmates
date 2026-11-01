import Foundation

// What a license file says: a company paid for the official builds for a number of people until a date. Nothing in
// OSMates depends on it (ADR-0095).
public struct License: Hashable, Sendable {
    public static let issuer = "https://osmates.com"
    public static let licenseeLength = 1...200

    public var id: UUID
    public var licensee: String
    public var seats: Int
    public var issuedAt: Date
    // The end of the paid period; the file is valid 30 days longer, until `expiresAt`.
    public var periodEnd: Date
    public var expiresAt: Date

    public init(id: UUID, licensee: String, seats: Int, issuedAt: Date, periodEnd: Date, expiresAt: Date) {
        self.id = id
        self.licensee = licensee
        self.seats = seats
        self.issuedAt = issuedAt
        self.periodEnd = periodEnd
        self.expiresAt = expiresAt
    }

    // Claims the issuer adds later are ignored.
    public init(claims: Data) throws(LicenseError) {
        let decoded: Claims
        do {
            decoded = try JSONDecoder().decode(Claims.self, from: claims)
        } catch {
            throw .invalidClaims("they aren't the claims of a license")
        }
        guard decoded.iss == Self.issuer else { throw .invalidClaims("another issuer signed it") }
        guard let id = UUID(uuidString: decoded.sub), decoded.sub == id.uuidString.lowercased() else {
            throw .invalidClaims("its subject isn't a license's identifier")
        }
        guard Self.isValidLicensee(decoded.licensee) else { throw .invalidClaims("its licensee isn't a name") }
        guard decoded.seats >= 1 else { throw .invalidClaims("it's for fewer than one person") }
        guard decoded.periodEnd <= decoded.exp else { throw .invalidClaims("its paid period ends after it expires") }
        self.init(
            id: id, licensee: decoded.licensee, seats: decoded.seats,
            issuedAt: Date(timeIntervalSince1970: TimeInterval(decoded.iat)),
            periodEnd: Date(timeIntervalSince1970: TimeInterval(decoded.periodEnd)),
            expiresAt: Date(timeIntervalSince1970: TimeInterval(decoded.exp)))
    }

    // No control, format, line or paragraph separator characters (Cc, Cf, Zl, Zp), so no bidi override changes how
    // the name reads.
    public static func isValidLicensee(_ licensee: String) -> Bool {
        let scalars = licensee.unicodeScalars
        return licenseeLength.contains(scalars.count)
            && scalars.allSatisfy { scalar in
                switch scalar.properties.generalCategory {
                case .control, .format, .lineSeparator, .paragraphSeparator: false
                default: true
                }
            }
    }

    // Ended on its `exp` itself, as RFC 7519 has it.
    public func standing(at date: Date) -> LicenseStanding {
        if date >= expiresAt { return .ended }
        if date >= periodEnd { return .grace }
        return .paid
    }

    private struct Claims: Decodable {
        var iss: String
        var sub: String
        var iat: Int64
        var exp: Int64
        var licensee: String
        var seats: Int
        var periodEnd: Int64

        enum CodingKeys: String, CodingKey {
            case iss, sub, iat, exp, licensee, seats
            case periodEnd = "period_end"
        }
    }
}

public enum LicenseStanding: String, Codable, Hashable, Sendable, CaseIterable {
    case paid
    // After the paid period, while a renewed file finds its way to the Mac.
    case grace
    case ended
}

// The license this Mac has, at a date.
public struct LicenseState: Hashable, Sendable {
    public var license: License?
    public var standing: LicenseStanding?
    // An administrator's profile set the file, which the app and the CLI then leave alone.
    public var isManaged: Bool
    // Why the stored file shows no license.
    public var problem: LicenseError?

    public init(
        license: License? = nil, standing: LicenseStanding? = nil, isManaged: Bool = false, problem: LicenseError? = nil
    ) {
        self.license = license
        self.standing = standing
        self.isManaged = isManaged
        self.problem = problem
    }
}

// `<name>.osmateslicense`: one JWS in compact serialization and an optional newline; readers ignore whitespace around
// the JWS.
public enum LicenseFile {
    public static let pathExtension = "osmateslicense"
    public static let typeIdentifier = "com.osmates.license"
    public static let maximumSize = 16 * 1024
}

public enum LicenseError: Error, Hashable, Sendable, CustomStringConvertible {
    case tooLarge
    case malformed
    case unsupportedHeader
    case unknownKey
    case badSignature
    case invalidClaims(String)
    case olderThanInstalled
    case managed
    case unreadable(String)

    public var description: String {
        switch self {
        case .tooLarge: "The file is over 16 KiB, so it isn't a license file."
        case .malformed: "The file isn't a license file."
        case .unsupportedHeader: "The license file's header isn't one OSMates reads."
        case .unknownKey: "The license file is signed by an unknown key."
        case .badSignature: "The license file's signature doesn't match its contents."
        case .invalidClaims(let reason): "The license file isn't valid: \(reason)."
        case .olderThanInstalled: "This Mac already has a newer file for this license."
        case .managed: "Set by your organization."
        case .unreadable(let reason): "The file can't be read: \(reason)"
        }
    }
}
