import Foundation

// A secret a guest never holds: its value stays in the Keychain and osmatesd, and a machine it is granted to sees a
// placeholder that osmatesd puts the value in place of on the way to the credential's hosts (ADR-0160).
public struct CredentialID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: UUID

    public init(_ rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }

    public init?(_ text: String) {
        guard let uuid = UUID(uuidString: text) else { return nil }
        rawValue = uuid
    }

    public var description: String {
        rawValue.uuidString
    }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(UUID.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// Everything of a credential but its value, which the Keychain item keeps apart and no reply carries.
public struct CredentialDefinition: Codable, Hashable, Sendable {
    public var id: CredentialID
    public var name: String
    public var uses: [CredentialUse]
    // The variable programs OSMates starts in the guest find the placeholder in; nil is none.
    public var variable: String?
    public var createdAt: Date
    public var changedAt: Date

    public init(
        id: CredentialID = CredentialID(), name: String, uses: [CredentialUse], variable: String? = nil,
        createdAt: Date = .now, changedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.uses = uses
        self.variable = variable
        self.createdAt = Credential.wholeSeconds(createdAt)
        self.changedAt = Credential.wholeSeconds(changedAt ?? createdAt)
    }

    public func validate() throws(CredentialError) {
        try Credential.validateName(name)
        try Credential.validate(uses)
        if let variable {
            try Credential.validateVariable(variable)
        }
    }

    // The use for a connection to `host`, of which there is at most one.
    public func use(for host: CredentialHost) -> CredentialUse? {
        uses.first { $0.host == host }
    }
}

// Where in a request to `host` the value goes.
public struct CredentialUse: Codable, Hashable, Sendable, CustomStringConvertible {
    public var host: CredentialHost
    public var place: CredentialPlace

    public init(host: CredentialHost, place: CredentialPlace) {
        self.host = host
        self.place = place
    }

    public var description: String {
        "\(place) on \(host)"
    }
}

// An exact DNS name in lower-case A-labels, and a port: never a wildcard, which covers hosts the person never saw,
// nor an IP literal, which a TLS server name can't carry (RFC 6066 3).
public struct CredentialHost: Codable, Hashable, Sendable, Comparable, CustomStringConvertible {
    public static let defaultPort: UInt16 = 443

    public var name: String
    public var port: UInt16

    public init(name: String, port: UInt16 = Self.defaultPort) {
        self.name = name
        self.port = port
    }

    // `name[:port]`, the name in any case.
    public init(parsing text: some StringProtocol) throws(CredentialError) {
        let text = String(text)
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard !text.hasPrefix("["), parts.count <= 2 else { throw .invalidHost(text, .ipAddress) }
        var port = Self.defaultPort
        if parts.count == 2 {
            guard parts[1].allSatisfy({ $0.isASCII && $0.isNumber }), let given = UInt16(parts[1]), given > 0 else {
                throw .invalidHost(text, .port)
            }
            port = given
        }
        self.init(name: Self.name(of: parts[0]), port: port)
        try validate()
    }

    // A name as hosts have it: lower-case, without a fully qualified name's root label. The worker routes a TLS server
    // name and osmatesd checks it by this.
    public static func name(of text: some StringProtocol) -> String {
        var name = text.lowercased()
        if name.hasSuffix(".") {
            name.removeLast()
        }
        return name
    }

    public func validate() throws(CredentialError) {
        guard !name.contains("*") else { throw .invalidHost(name, .wildcard) }
        let domain: DomainName
        do {
            domain = try DomainName(name)
        } catch .notASCII {
            throw .invalidHost(name, .notASCII)
        } catch {
            throw .invalidHost(name, .notAName)
        }
        guard domain.text == name else { throw .invalidHost(name, .notAName) }
        let labels = domain.labels
        guard
            labels.allSatisfy({ label in
                label.utf8.allSatisfy { Self.isLDH($0) } && label.first != "-" && label.last != "-"
            })
        else { throw .invalidHost(name, .notAName) }
        // A top-level label of digits alone makes an IPv4 address, never a name (RFC 3696 2).
        guard let last = labels.last, !last.allSatisfy(\.isNumber) else { throw .invalidHost(name, .ipAddress) }
        guard labels.count >= 2 else { throw .invalidHost(name, .singleLabel) }
        guard !domain.isLocallyServed else { throw .invalidHost(name, .locallyServed) }
        guard port > 0 else { throw .invalidHost(description, .port) }
    }

    private static func isLDH(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"): true
        default: false
        }
    }

    // As `Host` writes it: the name alone on 443 (RFC 9110 4.2.2, 7.2).
    public var description: String {
        port == Self.defaultPort ? name : "\(name):\(port)"
    }

    public static func < (lhs: CredentialHost, rhs: CredentialHost) -> Bool {
        (lhs.name, lhs.port) < (rhs.name, rhs.port)
    }
}

public enum CredentialPlace: Codable, Hashable, Sendable, CustomStringConvertible {
    // A header field whose value is the prefix, if any, then the value: `Authorization` with `Bearer `, or `x-api-key`.
    case header(field: String, prefix: String?)
    // The password of Basic authentication, beside the user the guest names (RFC 7617).
    case basic
    // A query parameter, percent-encoded (RFC 3986 2.1).
    case query(parameter: String)

    // Framing and hop-by-hop fields, which a proxy reads or drops itself (RFC 9110 7.6.1, RFC 9112 6, 7).
    static let refusedFields: Set<String> = [
        "host", "content-length", "transfer-encoding", "connection", "upgrade", "te", "trailer", "keep-alive",
    ]
    public static let longestPrefix = 64
    public static let longestName = 64

    public func validate() throws(CredentialError) {
        switch self {
        case .header(let field, let prefix):
            guard (1...Self.longestName).contains(field.utf8.count), field.utf8.allSatisfy(Self.isTokenByte) else {
                throw .invalidPlace(.fieldName(field))
            }
            let lowered = field.lowercased()
            guard !Self.refusedFields.contains(lowered), !lowered.hasPrefix("proxy-") else {
                throw .invalidPlace(.framingField(field))
            }
            if let prefix {
                guard (1...Self.longestPrefix).contains(prefix.utf8.count),
                    prefix.utf8.allSatisfy({ (0x20...0x7E).contains($0) }), prefix.first != " "
                else { throw .invalidPlace(.prefix(prefix)) }
            }
        case .basic:
            break
        case .query(let parameter):
            guard (1...Self.longestName).contains(parameter.utf8.count),
                parameter.utf8.allSatisfy(Self.isUnreserved)
            else { throw .invalidPlace(.parameter(parameter)) }
        }
    }

    // tchar (RFC 9110 5.6.2).
    static func isTokenByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"):
            true
        default:
            Array("!#$%&'*+-.^_`|~".utf8).contains(byte)
        }
    }

    // RFC 3986 2.3.
    static func isUnreserved(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"),
            UInt8(ascii: "~"):
            true
        default:
            false
        }
    }

    // A value in a header or Basic travels in a field, which carries no control character (RFC 9110 5.5).
    var takesControlCharacters: Bool {
        if case .query = self { true } else { false }
    }

    public var description: String {
        switch self {
        case .header(let field, let prefix?): "header \(field) after \"\(prefix)\""
        case .header(let field, nil): "header \(field)"
        case .basic: "Basic authentication's password"
        case .query(let parameter): "query parameter \(parameter)"
        }
    }
}

// What changes of a credential: its variable, its value, or its uses, which always come with a new value, so that no
// one without the value points it at another host.
public struct CredentialChange: Codable, Hashable, Sendable {
    public enum Variable: Codable, Hashable, Sendable {
        case set(String)
        case remove
    }

    public var variable: Variable?
    public var uses: [CredentialUse]?
    // The request carries a new value.
    public var value: Bool

    public init(variable: Variable? = nil, uses: [CredentialUse]? = nil, value: Bool = false) {
        self.variable = variable
        self.uses = uses
        self.value = value
    }

    public var isEmpty: Bool {
        variable == nil && uses == nil && !value
    }

    public func validate() throws(CredentialError) {
        guard !isEmpty else { throw .nothingToChange }
        if let uses {
            guard value else { throw .usesNeedValue }
            try Credential.validate(uses)
        }
        if case .set(let name) = variable {
            try Credential.validateVariable(name)
        }
    }

    public func applied(to definition: CredentialDefinition, at date: Date = .now) -> CredentialDefinition {
        var changed = definition
        switch variable {
        case .set(let name): changed.variable = name
        case .remove: changed.variable = nil
        case nil: break
        }
        if let uses {
            changed.uses = uses
        }
        changed.changedAt = Credential.wholeSeconds(date)
        return changed
    }
}

// A credential as osmatesd lists it: its definition and where it is granted, never its value.
public struct CredentialSummary: Codable, Hashable, Sendable {
    public var id: CredentialID
    public var name: String
    public var uses: [CredentialUse]
    public var variable: String?
    public var createdAt: Date
    public var changedAt: Date
    public var grants: [CredentialGrantSummary]

    public init(_ definition: CredentialDefinition, grants: [CredentialGrantSummary] = []) {
        id = definition.id
        name = definition.name
        uses = definition.uses
        variable = definition.variable
        createdAt = definition.createdAt
        changedAt = definition.changedAt
        self.grants = grants
    }

    public var definition: CredentialDefinition {
        CredentialDefinition(
            id: id, name: name, uses: uses, variable: variable, createdAt: createdAt, changedAt: changedAt)
    }
}

// A grant on one machine, as a listing shows it at the time it was made.
public struct CredentialGrantSummary: Codable, Hashable, Sendable {
    public var machine: String
    public var machineID: VirtualMachineID
    public var placeholder: String
    public var grantedAt: Date
    public var expiry: CredentialExpiry
    public var includesClones: Bool
    public var ended: CredentialGrantEnd?
    public var active: Bool

    public init(machine: String, machineID: VirtualMachineID, grant: CredentialGrant, at date: Date) {
        self.machine = machine
        self.machineID = machineID
        placeholder = grant.placeholder
        grantedAt = grant.grantedAt
        expiry = grant.expiry
        includesClones = grant.includesClones
        ended = grant.ended
        active = grant.isActive(at: date)
    }
}

public enum Credential {
    public static let longestName = 63
    public static let mostUses = 16
    public static let shortestValue = 8
    public static let longestValue = 8192
    public static let longestVariable = 128
    // Node reads the authority's file from it, which programs OSMates starts get beside the placeholders.
    public static let trustFileVariable = "NODE_EXTRA_CA_CERTS"

    // Variables the guest's programs need to start, and the one OSMates sets beside the placeholders.
    static let refusedVariables: Set<String> = [
        "PATH", "HOME", "USER", "LOGNAME", "SHELL", "PWD", "TMPDIR", "TEMP", "TMP", "SYSTEMROOT", "WINDIR", "COMSPEC",
        "USERPROFILE", "PATHEXT", trustFileVariable,
    ]

    // Lower-case letters, digits, hyphens and underscores, from a letter or a digit.
    public static func validateName(_ name: String) throws(CredentialError) {
        let bytes = Array(name.utf8)
        guard (1...longestName).contains(bytes.count),
            bytes.allSatisfy({ isLowerAlphanumeric($0) || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_") }),
            let first = bytes.first, isLowerAlphanumeric(first)
        else { throw .invalidName(name) }
    }

    private static func isLowerAlphanumeric(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    // A portable name (POSIX.1-2024 8.1), compared without case as Windows compares it.
    public static func validateVariable(_ name: String) throws(CredentialError) {
        let bytes = Array(name.utf8)
        guard (1...longestVariable).contains(bytes.count), let first = bytes.first,
            first == UInt8(ascii: "_") || isLetter(first),
            bytes.allSatisfy({ isLetter($0) || $0 == UInt8(ascii: "_") || (0x30...0x39).contains($0) })
        else { throw .invalidVariable(name) }
        guard !refusedVariables.contains(name.uppercased()) else { throw .reservedVariable(name) }
    }

    private static func isLetter(_ byte: UInt8) -> Bool {
        (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
    }

    public static func validate(_ uses: [CredentialUse]) throws(CredentialError) {
        guard !uses.isEmpty else { throw .noUses }
        guard uses.count <= mostUses else { throw .tooManyUses(uses.count) }
        var hosts: Set<CredentialHost> = []
        for use in uses {
            try use.host.validate()
            try use.place.validate()
            guard hosts.insert(use.host).inserted else { throw .repeatedHost(use.host.description) }
        }
    }

    // 8 to 8192 bytes; in a header or Basic, no control character, and in a header no space at either end, which a
    // field's reader would take off (RFC 9110 5.5).
    public static func validateValue(_ value: Data, for uses: [CredentialUse]) throws(CredentialError) {
        guard value.count >= shortestValue else { throw .valueTooShort(value.count) }
        guard value.count <= longestValue else { throw .valueTooLong(value.count) }
        if uses.contains(where: { !$0.place.takesControlCharacters }) {
            guard !value.contains(where: { $0 < 0x20 || $0 == 0x7F }) else { throw .valueHasControlCharacters }
        }
        if uses.contains(where: { if case .header = $0.place { true } else { false } }) {
            guard value.first != 0x20, value.last != 0x20 else { throw .valueHasOuterSpaces }
        }
    }

    // config.json and the Keychain keep whole seconds.
    static func wholeSeconds(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }
}

public enum CredentialError: Error, Hashable, Sendable, CustomStringConvertible {
    public enum HostProblem: String, Hashable, Sendable {
        case wildcard, ipAddress, notASCII, notAName, singleLabel, locallyServed, port
    }

    public enum PlaceProblem: Hashable, Sendable {
        case fieldName(String)
        case framingField(String)
        case prefix(String)
        case parameter(String)
    }

    case invalidName(String)
    case invalidHost(String, HostProblem)
    case invalidPlace(PlaceProblem)
    case noUses
    case tooManyUses(Int)
    case repeatedHost(String)
    case invalidVariable(String)
    case reservedVariable(String)
    case valueTooShort(Int)
    case valueTooLong(Int)
    case valueHasControlCharacters
    case valueHasOuterSpaces
    case nothingToChange
    case usesNeedValue
    case invalidExpiry(String)
    case invalidPlaceholder(String)
    case repeatedGrant(String)

    public var description: String {
        switch self {
        case .invalidName(let name):
            "\"\(name)\" is not a credential name: use 1 to \(Credential.longestName) lower-case letters, digits, "
                + "hyphens and underscores, starting with a letter or a digit."
        case .invalidHost(let host, let problem): Self.host(host, problem)
        case .invalidPlace(.fieldName(let field)):
            "\"\(field)\" is not a header field's name: use 1 to \(CredentialPlace.longestName) letters, digits and "
                + "!#$%&'*+-.^_`|~."
        case .invalidPlace(.framingField(let field)):
            "\(field) frames the request or belongs to one connection, so it can't carry a credential."
        case .invalidPlace(.prefix(let prefix)):
            "\"\(prefix)\" is not a prefix: use 1 to \(CredentialPlace.longestPrefix) printable ASCII characters, "
                + "not starting with a space, such as \"Bearer \"."
        case .invalidPlace(.parameter(let parameter)):
            "\"\(parameter)\" is not a query parameter's name: use 1 to \(CredentialPlace.longestName) letters, "
                + "digits and -._~."
        case .noUses: "A credential needs at least one host to be sent to."
        case .tooManyUses(let count): "A credential has at most \(Credential.mostUses) hosts, not \(count)."
        case .repeatedHost(let host): "\(host) is given twice; a credential goes to each host in one place."
        case .invalidVariable(let name):
            "\"\(name)\" is not a variable's name: use letters, digits and underscores, not starting with a digit, "
                + "at most \(Credential.longestVariable) of them."
        case .reservedVariable(let name):
            "\(name) is a variable programs need to start, or one OSMates sets itself; choose another name."
        case .valueTooShort(let count):
            "The value has \(count) bytes; a credential's value has at least \(Credential.shortestValue)."
        case .valueTooLong(let count):
            "The value has \(count) bytes; a credential's value has at most \(Credential.longestValue)."
        case .valueHasControlCharacters:
            "The value has a control character, such as a line break or a tab, which a header or Basic "
                + "authentication can't carry."
        case .valueHasOuterSpaces:
            "The value starts or ends with a space, which a header's reader takes off."
        case .nothingToChange: "Say what changes: the variable, the value, or the hosts with a new value."
        case .usesNeedValue:
            "Changing where a credential goes takes its value again, so that only someone who has it can point it at "
                + "another host."
        case .invalidExpiry(let reason): reason
        case .invalidPlaceholder(let text): "\"\(text)\" is not a placeholder of OSMates'."
        case .repeatedGrant(let credential): "The machine holds two grants of credential \(credential)."
        }
    }

    private static func host(_ host: String, _ problem: HostProblem) -> String {
        switch problem {
        case .wildcard: "\(host): a credential goes to exact host names, without wildcards."
        case .ipAddress: "\(host) is an IP address; a credential goes to host names, which TLS names the server by."
        case .notASCII: "\(host) is not ASCII: write it as its A-label, which starts with xn--."
        case .notAName: "\(host) is not a host name: use letters, digits and hyphens in labels joined by dots."
        case .singleLabel: "\(host) is a single label; use the full name, such as api.\(host).com."
        case .locallyServed: "\(host) is answered on the machine's own network, never by a service outside it."
        case .port: "\(host) does not end in a port from 1 to 65535."
        }
    }
}
