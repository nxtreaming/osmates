import Foundation

// No value here holds a token or a verifier: those stay in osmatesd's account client.

public enum AccountAvailability: String, Codable, Hashable, Sendable, CaseIterable {
    // A build without the official app's private package, which never signs in and sends nothing.
    case notInThisBuild
    case signedOut
    case signedIn
}

// What osmatesd knows of this Mac's account from memory and disk, without the network.
public struct AccountStatus: Codable, Hashable, Sendable {
    public var availability: AccountAvailability
    // What the trail names the account by, never its address.
    public var accountID: AccountID?
    public var email: String?
    // The names of the teams whose seat the person holds.
    public var teams: [String]
    public var thisMac: AccountMac?
    // The account's Macs that hold one of its places, of `macLimit`.
    public var macsInUse: Int?
    public var macLimit: Int?
    // Shown signed out too, since an activation file is made for it.
    public var machineID: String?
    public var lastConfirmed: Date?
    public var manageURL: URL?
    public var problem: AccountProblem?

    public init(
        availability: AccountAvailability, accountID: AccountID? = nil, email: String? = nil, teams: [String] = [],
        thisMac: AccountMac? = nil, macsInUse: Int? = nil, macLimit: Int? = nil, machineID: String? = nil,
        lastConfirmed: Date? = nil, manageURL: URL? = nil, problem: AccountProblem? = nil
    ) {
        self.availability = availability
        self.accountID = accountID
        self.email = email
        self.teams = teams
        self.thisMac = thisMac
        self.macsInUse = macsInUse
        self.macLimit = macLimit
        self.machineID = machineID
        self.lastConfirmed = lastConfirmed
        self.manageURL = manageURL
        self.problem = problem
    }

    public static let notInThisBuild = AccountStatus(availability: .notInThisBuild)

    // The account's page as a person types it, such as account.tablepro.app, from the private package's endpoints.
    public var manageHost: String? {
        guard let manageURL, let host = manageURL.host(), !host.isEmpty else { return nil }
        return manageURL.port.map { "\(host):\($0)" } ?? host
    }

    // Removing another Mac frees a place that this Mac then takes.
    public func holdsNoPlace(_ entitlement: Entitlement?) -> Bool {
        if case .macLimit? = entitlement?.lapse { return true }
        return availability == .signedIn && thisMac == nil
    }

    // Signed out, only an activation file gives this Mac Pro or Team.
    public func activatedUntil(_ entitlement: Entitlement, at now: Date) -> Date? {
        guard availability == .signedOut, entitlement.edition != .free else { return nil }
        return thisMac?.heldOffline(at: now) ?? entitlement.validThrough
    }

    // An unconfirmed edition's standing already says the service is unreachable.
    public func problem(besides entitlement: Entitlement) -> AccountProblem? {
        if case .unreachable? = problem, case .unconfirmed? = entitlement.lapse { return nil }
        return problem
    }
}

// Why the account's word may be stale; the last word holds until it runs out.
public enum AccountProblem: Codable, Hashable, Sendable {
    case unreachable(since: Date)
    // Locked, or the item skipped rather than ask the person, as over SSH with nobody logged in at the Mac.
    case keychainUnavailable
    // Sign-out couldn't tell the account service; this Mac forgot the sign-in anyway, and the service's copy expires.
    case revokeFailed
}

// The account service's TypeID of a Mac, such as dev_01jbvh7pn9e3sv4bzq4rqk4kzh; it goes into a request's path.
public struct AccountMacID: Hashable, Sendable, Codable, LosslessStringConvertible {
    public let rawValue: String

    static let prefix = "dev_"
    static let digits = Set("0123456789abcdefghjkmnpqrstvwxyz".utf8)

    public init?(_ description: String) {
        guard Self.isTypeID(description, prefix: Self.prefix) else { return nil }
        rawValue = description
    }

    // 26 lowercase Crockford base32 digits after the prefix, the first at most 7, as TypeID encodes 128 bits.
    static func isTypeID(_ text: String, prefix: String) -> Bool {
        let suffix = text.utf8.dropFirst(prefix.utf8.count)
        guard text.hasPrefix(prefix), suffix.count == 26, suffix.allSatisfy(digits.contains), let first = suffix.first
        else { return false }
        return first <= UInt8(ascii: "7")
    }

    public var description: String { rawValue }

    public init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let id = AccountMacID(text) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "\(text) is not a Mac's ID."))
        }
        self = id
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// The account service's TypeID of an account, such as acct_01jbvh7pn9e3sv4bzq4rqk4kzh: its entitlements' subject.
public struct AccountID: Hashable, Sendable, Codable, LosslessStringConvertible {
    public let rawValue: String

    static let prefix = "acct_"

    public init?(_ description: String) {
        guard AccountMacID.isTypeID(description, prefix: Self.prefix) else { return nil }
        rawValue = description
    }

    public var description: String { rawValue }

    public init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let id = AccountID(text) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath, debugDescription: "\(text) is not an account's ID."))
        }
        self = id
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// The account service's TypeID of a team, such as team_01jbvh7pn9e3sv4bzq4rqk4kzh, which an organization's
// `OrganizationTeam` names and a Mac's report to the team carries (ADR-0239).
public struct AccountTeamID: Hashable, Sendable, Codable, LosslessStringConvertible {
    public let rawValue: String

    static let prefix = "team_"

    public init?(_ description: String) {
        guard AccountMacID.isTypeID(description, prefix: Self.prefix) else { return nil }
        rawValue = description
    }

    public var description: String { rawValue }

    public init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let id = AccountTeamID(text) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "\(text) is not a team's ID."))
        }
        self = id
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct AccountMac: Codable, Hashable, Sendable, Identifiable {
    public var id: AccountMacID
    public var name: String
    public var lastSeen: Date?
    // Nil while it holds none of the account's places.
    public var licensedSince: Date?
    // Its last activation file holds until then, and the account can't remove it before.
    public var offlineUntil: Date?
    public var isThisMac: Bool

    public init(
        id: AccountMacID, name: String, lastSeen: Date? = nil, licensedSince: Date? = nil, offlineUntil: Date? = nil,
        isThisMac: Bool = false
    ) {
        self.id = id
        self.name = name
        self.lastSeen = lastSeen
        self.licensedSince = licensedSince
        self.offlineUntil = offlineUntil
        self.isThisMac = isThisMac
    }

    public func heldOffline(at now: Date) -> Date? {
        offlineUntil.flatMap { $0 > now ? $0 : nil }
    }
}

extension [AccountMac] {
    // This Mac first, then the most recently seen.
    public func listed() -> [AccountMac] {
        sorted { first, second in
            if first.isThisMac != second.isThisMac {
                return first.isThisMac
            }
            if first.lastSeen != second.lastSeen {
                return (first.lastSeen ?? .distantPast) > (second.lastSeen ?? .distantPast)
            }
            return first.name.localizedStandardCompare(second.name) == .orderedAscending
        }
    }
}

// A sign-in osmatesd holds open, from its begin to its end.
public struct AccountFlowID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let uuid: UUID

    public init(_ uuid: UUID = UUID()) {
        self.uuid = uuid
    }

    public var description: String { uuid.uuidString.lowercased() }

    public init(from decoder: any Decoder) throws {
        uuid = try decoder.singleValueContainer().decode(UUID.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(uuid)
    }
}

// Where the browser answers: a private-use scheme, or an https address the app claims (RFC 8252 section 7).
public enum BrowserCallback: Codable, Hashable, Sendable {
    case customScheme(String)
    case https(host: String, path: String)
}

// The app opens the page and hands the address it answers at back to osmatesd (RFC 6749, RFC 7636).
public struct AccountBrowserSignIn: Codable, Hashable, Sendable {
    public var flow: AccountFlowID
    public var authorizationURL: URL
    public var callback: BrowserCallback

    public init(flow: AccountFlowID, authorizationURL: URL, callback: BrowserCallback) {
        self.flow = flow
        self.authorizationURL = authorizationURL
        self.callback = callback
    }
}

// The code the person enters at the page, from any browser, while osmatesd polls the account service (RFC 8628).
public struct AccountDeviceCode: Codable, Hashable, Sendable {
    public var flow: AccountFlowID
    public var userCode: String
    public var verificationURI: URL
    public var expiresAt: Date

    public init(flow: AccountFlowID, userCode: String, verificationURI: URL, expiresAt: Date) {
        self.flow = flow
        self.userCode = userCode
        self.verificationURI = verificationURI
        self.expiresAt = expiresAt
    }
}

// Where a device code's sign-in stands when a wait for it ends.
public enum AccountDeviceCodeOutcome: Codable, Hashable, Sendable {
    case waiting
    case signedIn(AccountStatus)
    case failed(AccountSignInProblem)
}

public enum AccountSignInProblem: Codable, Hashable, Sendable {
    // On the account's page, by the person or the account service.
    case denied
    // Not finished within its 10 minutes.
    case expired
    case cancelled
    // osmatesd holds no sign-in by that flow: it ended, or osmatesd started again since.
    case notOpen
    // The browser's answer has another state or issuer, or isn't a callback at all (RFC 6749 10.12, RFC 9207).
    case callbackRefused
    // An error code of RFC 6749 section 5.2.
    case refused(code: String)
    case unreachable
}

// The account's page makes a signed token of a few KiB, so anything larger is no activation file.
public enum AccountFile {
    public static let maximumSize = 16 * 1024
}

public enum AccountFileProblem: Codable, Hashable, Sendable {
    case otherMac
    case expired(on: Date)
    // Its signature or its form doesn't check out.
    case damaged
    // Another product's file, the account's online word, or no account's file at all.
    case notOSMates
}
