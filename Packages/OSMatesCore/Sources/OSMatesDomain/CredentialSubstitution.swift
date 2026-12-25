import Foundation

// A request's head as the proxy read it (RFC 9112 2.1, 3, 5): the request line in ASCII, and the fields in order with
// their values as bytes, without the whitespace around them.
public struct ProxyRequestHead: Hashable, Sendable {
    public var method: String
    public var target: String
    public var version: String
    public var fields: [ProxyField]

    public init(method: String, target: String, version: String = "HTTP/1.1", fields: [ProxyField]) {
        self.method = method
        self.target = target
        self.version = version
        self.fields = fields
    }

    public func indices(of name: String) -> [Int] {
        fields.indices.filter { fields[$0].isNamed(name) }
    }
}

public struct ProxyField: Hashable, Sendable {
    public var name: String
    public var value: [UInt8]

    public init(name: String, value: [UInt8]) {
        self.name = name
        self.value = value
    }

    public init(_ name: String, _ value: String) {
        self.init(name: name, value: Array(value.utf8))
    }

    // Field names compare without case (RFC 9110 5.1).
    public func isNamed(_ other: String) -> Bool {
        name.utf8.count == other.utf8.count && name.lowercased() == other.lowercased()
    }
}

// The four forms of a request's target (RFC 9112 3.2).
public enum RequestTarget: Hashable, Sendable {
    case origin(path: String, query: String?)
    case absolute(scheme: String, authority: String, path: String, query: String?)
    case authority(String)
    case asterisk

    // Nil for a target with a byte outside visible ASCII, or a fragment, which no request carries (RFC 9112 3.2).
    public init?(_ text: String) {
        guard !text.isEmpty, text.utf8.allSatisfy({ (0x21...0x7E).contains($0) && $0 != UInt8(ascii: "#") }) else {
            return nil
        }
        if text == "*" {
            self = .asterisk
            return
        }
        if text.hasPrefix("/") {
            let (path, query) = Self.splitQuery(text[...])
            self = .origin(path: path, query: query)
            return
        }
        if let separator = text.range(of: "://") {
            let scheme = text[..<separator.lowerBound]
            guard let first = scheme.utf8.first, Self.isLetter(first),
                scheme.utf8.allSatisfy({ Self.isLetter($0) || (0x30...0x39).contains($0) || "+-.".utf8.contains($0) })
            else { return nil }
            let rest = text[separator.upperBound...]
            let end = rest.firstIndex { $0 == "/" || $0 == "?" } ?? rest.endIndex
            let authority = String(rest[..<end])
            guard !authority.isEmpty else { return nil }
            let (path, query) = Self.splitQuery(rest[end...])
            self = .absolute(scheme: String(scheme), authority: authority, path: path, query: query)
            return
        }
        guard !text.contains("/"), !text.contains("?") else { return nil }
        self = .authority(text)
    }

    private static func splitQuery(_ text: Substring) -> (path: String, query: String?) {
        guard let mark = text.firstIndex(of: "?") else { return (String(text), nil) }
        return (String(text[..<mark]), String(text[text.index(after: mark)...]))
    }

    private static func isLetter(_ byte: UInt8) -> Bool {
        (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
    }

    public var text: String {
        switch self {
        case .origin(let path, let query): path + (query.map { "?" + $0 } ?? "")
        case .absolute(let scheme, let authority, let path, let query):
            "\(scheme)://\(authority)\(path)" + (query.map { "?" + $0 } ?? "")
        case .authority(let authority): authority
        case .asterisk: "*"
        }
    }
}

// One grant on the machine as the proxy holds it: the value only while the grant is active (ADR-0160).
public struct CredentialPlanEntry: Hashable, Sendable, CustomStringConvertible {
    public var credential: CredentialID
    public var name: String
    public var placeholder: String
    public var uses: [CredentialUse]
    public var value: Data?
    // A timed grant's end, which the proxy checks on every request.
    public var expires: Date?

    public init(
        credential: CredentialID, name: String = "", placeholder: String, uses: [CredentialUse], value: Data?,
        expires: Date? = nil
    ) {
        self.credential = credential
        self.name = name
        self.placeholder = placeholder
        self.uses = uses
        self.value = value
        self.expires = expires
    }

    public var isActive: Bool { value != nil }

    // Without its value once its end has come.
    public func asOf(_ date: Date) -> CredentialPlanEntry {
        guard let expires, date >= expires else { return self }
        var ended = self
        ended.value = nil
        return ended
    }

    public var hosts: [CredentialHost] { uses.map(\.host) }

    // Never the value, so that no log or description carries it.
    public var description: String {
        "credential \(name.isEmpty ? credential.description : name) as \(placeholder), \(isActive ? "active" : "ended")"
    }
}

// Where a placeholder goes in a request, and what the proxy turns back in the response (ADR-0160).
public enum CredentialSubstitution {
    public struct Forward: Hashable, Sendable {
        // In origin form, with each placeholder in its place replaced.
        public var head: ProxyRequestHead
        public var used: [CredentialID]
        public var misplaced: [Misplacement]
        // Longest first: what the response may carry, and what it turns back into.
        public var responsePatterns: [ResponsePattern]
    }

    public struct Refusal: Error, Hashable, Sendable {
        public var status: Int
        public var reason: Reason
        public var credential: CredentialID?

        public init(_ status: Int, _ reason: Reason, credential: CredentialID? = nil) {
            self.status = status
            self.reason = reason
            self.credential = credential
        }
    }

    public enum Reason: String, Hashable, Sendable, CaseIterable {
        case noHost, repeatedHost, invalidHost, otherHost
        case invalidTarget, otherTarget, userinfo, asteriskWithoutOptions
        case connect
        case grantEnded

        public var sentence: String {
            switch self {
            case .noHost: "The request has no Host field."
            case .repeatedHost: "The request has more than one Host field."
            case .invalidHost: "The request's Host field is not a host and port."
            case .otherHost: "The request's Host names another host than the connection's."
            case .invalidTarget: "The request's target is not a path, an https URL or *."
            case .otherTarget: "The request's target names another scheme, host or port than the connection's."
            case .userinfo: "The request's target carries a user name, which an https URL doesn't."
            case .asteriskWithoutOptions: "Only OPTIONS takes * as its target."
            case .connect: "OSMates' proxy opens no tunnels."
            case .grantEnded: "The request carries the placeholder of a credential whose grant to this machine ended."
            }
        }
    }

    public struct Misplacement: Hashable, Sendable {
        public enum Location: Hashable, Sendable, CustomStringConvertible {
            case field(String)
            case target
            // Inside Basic credentials, outside the password.
            case basic
            // The request's body or trailers, which the proxy passes on as they came.
            case body

            // As Proxy-Status' details and the egress log name it: a field by its lower-case name.
            public var description: String {
                switch self {
                case .field(let name): "field \(name.lowercased())"
                case .target: "target"
                case .basic: "basic"
                case .body: "body"
                }
            }
        }

        public var credential: CredentialID
        public var location: Location

        public init(credential: CredentialID, location: Location) {
            self.credential = credential
            self.location = location
        }
    }

    public struct ResponsePattern: Hashable, Sendable {
        public var match: [UInt8]
        public var replacement: [UInt8]

        public init(match: [UInt8], replacement: [UInt8]) {
            self.match = match
            self.replacement = replacement
        }
    }

    public static func apply(
        to head: ProxyRequestHead, on connection: CredentialHost, entries: [CredentialPlanEntry]
    ) -> Result<Forward, Refusal> {
        do {
            return .success(try forward(head, on: connection, entries: entries))
        } catch {
            return .failure(error)
        }
    }

    // They ask for an answer in parts (RFC 9110 14.2, RFC 3229 10.5.3), and a value cut in two passes the scan.
    static let partialFields: Set<String> = ["range", "if-range", "a-im"]

    private static func forward(
        _ head: ProxyRequestHead, on connection: CredentialHost, entries: [CredentialPlanEntry]
    ) throws(Refusal) -> Forward {
        guard head.method != "CONNECT" else { throw Refusal(405, .connect) }
        let hosts = head.indices(of: "Host")
        guard let host = hosts.first else { throw Refusal(400, .noHost) }
        guard hosts.count == 1 else { throw Refusal(400, .repeatedHost) }
        guard let named = authority(String(decoding: head.fields[host].value, as: UTF8.self)) else {
            throw Refusal(400, .invalidHost)
        }
        guard named == connection else { throw Refusal(421, .otherHost) }
        var request = head
        request.target = try originForm(of: head, on: connection)

        let here = entries.filter { $0.uses.contains { $0.host == connection } }
        for entry in here where !entry.isActive && carries(request, entry.placeholder) {
            throw Refusal(403, .grantEnded, credential: entry.credential)
        }
        var used: [CredentialID] = []
        var patterns: [ResponsePattern] = []
        for entry in here {
            guard let value = entry.value, let use = entry.uses.first(where: { $0.host == connection }) else {
                continue
            }
            let placeholder = Array(entry.placeholder.utf8)
            patterns += valuePatterns(Array(value), placeholder: placeholder)
            switch use.place {
            case .header(let field, let prefix):
                let prefix = Array((prefix ?? "").utf8)
                let found = request.indices(of: field)
                if found.count == 1, request.fields[found[0]].value == prefix + placeholder {
                    request.fields[found[0]].value = prefix + Array(value)
                    used.append(entry.credential)
                }
            case .basic:
                let found = request.indices(of: "Authorization")
                guard found.count == 1, let basic = Basic(request.fields[found[0]].value),
                    basic.password == placeholder
                else { break }
                let written = Basic(user: basic.user, password: Array(value))
                request.fields[found[0]].value = written.field
                patterns.append(ResponsePattern(match: written.token, replacement: basic.token))
                used.append(entry.credential)
            case .query(let parameter):
                guard case .origin(let path, let query?) = RequestTarget(request.target),
                    let replaced = replacing(parameter, placeholder: placeholder, with: Array(value), in: query)
                else { break }
                request.target = RequestTarget.origin(path: path, query: replaced).text
                used.append(entry.credential)
            }
        }
        if !patterns.isEmpty {
            request.fields.removeAll { partialFields.contains($0.name.lowercased()) }
        }
        return Forward(
            head: request, used: used,
            misplaced: entries.flatMap { misplacements(of: $0, in: request) },
            responsePatterns: ordered(patterns))
    }

    // An absolute target of the connection's https origin becomes its path and query (RFC 9112 3.2.2).
    private static func originForm(of head: ProxyRequestHead, on connection: CredentialHost) throws(Refusal) -> String {
        guard let target = RequestTarget(head.target) else { throw Refusal(400, .invalidTarget) }
        switch target {
        case .origin:
            return target.text
        case .asterisk:
            guard head.method == "OPTIONS" else { throw Refusal(400, .asteriskWithoutOptions) }
            return target.text
        case .authority:
            throw Refusal(400, .invalidTarget)
        case .absolute(let scheme, let authority, let path, let query):
            guard !authority.contains("@") else { throw Refusal(400, .userinfo) }
            guard scheme.lowercased() == "https", Self.authority(authority) == connection else {
                throw Refusal(421, .otherTarget)
            }
            return RequestTarget.origin(path: path.isEmpty ? "/" : path, query: query).text
        }
    }

    // `host[:port]`, 443 when the port is left out (RFC 9110 4.2.2, 7.2); nil for anything else.
    static func authority(_ text: String) -> CredentialHost? {
        guard !text.hasPrefix("["), !text.contains("@") else { return nil }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), !parts[0].isEmpty else { return nil }
        var port = CredentialHost.defaultPort
        if parts.count == 2, !parts[1].isEmpty {
            guard parts[1].allSatisfy({ $0.isASCII && $0.isNumber }), let given = UInt16(parts[1]) else { return nil }
            port = given
        }
        return CredentialHost(name: parts[0].lowercased(), port: port)
    }

    private static func carries(_ head: ProxyRequestHead, _ placeholder: String) -> Bool {
        let bytes = Array(placeholder.utf8)
        return head.target.contains(placeholder)
            || head.fields.contains { field in
                field.value.contains(bytes)
                    || (field.isNamed("Authorization") && Basic(field.value).map { $0.decoded.contains(bytes) } == true)
            }
    }

    private static func misplacements(of entry: CredentialPlanEntry, in head: ProxyRequestHead) -> [Misplacement] {
        let bytes = Array(entry.placeholder.utf8)
        var found: [Misplacement] = []
        if head.target.contains(entry.placeholder) {
            found.append(Misplacement(credential: entry.credential, location: .target))
        }
        for field in head.fields {
            if field.value.contains(bytes) {
                found.append(Misplacement(credential: entry.credential, location: .field(field.name)))
            } else if field.isNamed("Authorization"), let basic = Basic(field.value), basic.decoded.contains(bytes) {
                found.append(Misplacement(credential: entry.credential, location: .basic))
            }
        }
        return found
    }

    // The query with the one parameter of that name whose value is the placeholder given the value, percent-encoded;
    // nil when it is missing or repeated, as then the request is ambiguous.
    private static func replacing(
        _ parameter: String, placeholder: [UInt8], with value: [UInt8], in query: String
    ) -> String? {
        var pairs = query.split(separator: "&", omittingEmptySubsequences: false).map(String.init)
        let named = pairs.indices.filter { index in
            let name = pairs[index].split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)[0]
            return percentDecoded(name) == Array(parameter.utf8)
        }
        guard named.count == 1 else { return nil }
        let parts = pairs[named[0]].split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, percentDecoded(parts[1]) == placeholder else { return nil }
        let encoded = String(decoding: percentEncoded(value, uppercase: true), as: UTF8.self)
        pairs[named[0]] = String(parts[0]) + "=" + encoded
        return pairs.joined(separator: "&")
    }

    // The value as it is, and percent-encoded with upper- and lower-case hex (RFC 3986 2.1), each turned back.
    private static func valuePatterns(_ value: [UInt8], placeholder: [UInt8]) -> [ResponsePattern] {
        [value, percentEncoded(value, uppercase: true), percentEncoded(value, uppercase: false)].map {
            ResponsePattern(match: $0, replacement: placeholder)
        }
    }

    private static func ordered(_ patterns: [ResponsePattern]) -> [ResponsePattern] {
        var seen: Set<[UInt8]> = []
        return patterns.filter { seen.insert($0.match).inserted }.sorted { $0.match.count > $1.match.count }
    }

    // Every byte but the unreserved ones (RFC 3986 2.3).
    public static func percentEncoded(_ bytes: [UInt8], uppercase: Bool) -> [UInt8] {
        let digits = Array((uppercase ? "0123456789ABCDEF" : "0123456789abcdef").utf8)
        var encoded: [UInt8] = []
        encoded.reserveCapacity(bytes.count * 3)
        for byte in bytes {
            if CredentialPlace.isUnreserved(byte) {
                encoded.append(byte)
            } else {
                encoded += [UInt8(ascii: "%"), digits[Int(byte >> 4)], digits[Int(byte & 0x0F)]]
            }
        }
        return encoded
    }

    // Nil for a `%` without two hex digits after it.
    public static func percentDecoded(_ text: some StringProtocol) -> [UInt8]? {
        var bytes = Array(text.utf8)[...]
        var decoded: [UInt8] = []
        while let byte = bytes.popFirst() {
            guard byte == UInt8(ascii: "%") else {
                decoded.append(byte)
                continue
            }
            guard let high = bytes.popFirst().flatMap(hexValue), let low = bytes.popFirst().flatMap(hexValue) else {
                return nil
            }
            decoded.append(high << 4 | low)
        }
        return decoded
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
        default: nil
        }
    }

    // Basic credentials: `Basic`, spaces, then base64 of the user, a colon and the password; the user has no colon
    // (RFC 7617 2).
    struct Basic: Hashable, Sendable {
        var user: [UInt8]
        var password: [UInt8]
        var token: [UInt8]

        init(user: [UInt8], password: [UInt8]) {
            self.user = user
            self.password = password
            token = Array(Data(user + [UInt8(ascii: ":")] + password).base64EncodedData())
        }

        init?(_ field: [UInt8]) {
            let scheme = Array("basic".utf8)
            guard field.count > scheme.count, Array(field.prefix(scheme.count)).map(Self.lowercased) == scheme,
                field[scheme.count] == UInt8(ascii: " ")
            else { return nil }
            let token = Array(field.dropFirst(scheme.count).drop { $0 == UInt8(ascii: " ") })
            guard let decoded = Data(base64Encoded: Data(token)).map(Array.init),
                let colon = decoded.firstIndex(of: UInt8(ascii: ":"))
            else { return nil }
            user = Array(decoded[..<colon])
            password = Array(decoded[(colon + 1)...])
            self.token = token
        }

        var decoded: [UInt8] { user + [UInt8(ascii: ":")] + password }
        var field: [UInt8] { Array("Basic ".utf8) + token }

        private static func lowercased(_ byte: UInt8) -> UInt8 {
            (0x41...0x5A).contains(byte) ? byte + 0x20 : byte
        }
    }
}
