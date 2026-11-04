import Foundation

// A DNS name in ASCII, compared without case or a trailing dot (RFC 4343): labels of 1 to 63 characters, at most
// 253 in all (RFC 1035 2.3.4). An internationalized name is written as its A-label (RFC 5890).
public struct DomainName: Hashable, Sendable, Comparable, CustomStringConvertible {
    public let text: String

    public init(_ text: some StringProtocol) throws(DomainNameError) {
        var name = String(text)
        if name.hasSuffix(".") {
            name.removeLast()
        }
        guard !name.isEmpty else { throw .empty }
        guard name.unicodeScalars.allSatisfy(\.isASCII) else { throw .notASCII(name) }
        name = name.lowercased()
        guard name.utf8.count <= 253 else { throw .tooLong(name) }
        for label in name.split(separator: ".", omittingEmptySubsequences: false) {
            guard !label.isEmpty else { throw .emptyLabel(name) }
            guard label.utf8.count <= 63 else { throw .labelTooLong(String(label)) }
            guard label.utf8.allSatisfy(Self.isLabelByte) else { throw .badCharacter(name) }
        }
        self.text = name
    }

    // Letters, digits, hyphens and the underscores of service names such as `_dns.resolver.arpa`.
    private static func isLabelByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"),
            UInt8(ascii: "_"):
            true
        default:
            false
        }
    }

    public var labels: [Substring] {
        text.split(separator: ".")
    }

    // Itself or a name under `other`, on a label boundary.
    public func isWithin(_ other: DomainName) -> Bool {
        text == other.text || text.hasSuffix("." + other.text)
    }

    // Answered by the forwarder, never asked of the Mac: multicast DNS's domain (RFC 6762 3), link-local reverse zones,
    // `localhost` (RFC 6761 6.3) and `resolver.arpa` (RFC 9462 6.4).
    public var isLocallyServed: Bool {
        Self.locallyServed.contains { isWithin($0) }
    }

    public var isResolverArpa: Bool {
        isWithin(Self.resolverArpa)
    }

    private static func known(_ text: String) -> DomainName {
        guard let name = try? DomainName(text) else { preconditionFailure("\(text) is a name") }
        return name
    }

    static let resolverArpa = known("resolver.arpa")
    static let locallyServed: [DomainName] = [
        "local", "localhost", "254.169.in-addr.arpa", "8.e.f.ip6.arpa", "9.e.f.ip6.arpa", "a.e.f.ip6.arpa",
        "b.e.f.ip6.arpa", "resolver.arpa",
    ].map(known)

    public var description: String { text }

    public static func < (lhs: DomainName, rhs: DomainName) -> Bool {
        lhs.text < rhs.text
    }
}

public enum DomainNameError: Error, Hashable, Sendable, CustomStringConvertible {
    case empty
    case notASCII(String)
    case tooLong(String)
    case emptyLabel(String)
    case labelTooLong(String)
    case badCharacter(String)

    public var description: String {
        switch self {
        case .empty: "the name is empty"
        case .notASCII(let name): "\(name) is not ASCII: write it as its A-label, which starts with xn--"
        case .tooLong: "a name has at most 253 characters"
        case .emptyLabel(let name): "\(name) has an empty label"
        case .labelTooLong(let label): "\(label) is longer than a label's 63 characters"
        case .badCharacter(let name): "\(name) has a character other than letters, digits, - and _"
        }
    }
}

// A name rule's destination: the name itself, or the names under it, never the name (`*.github.com`).
public enum DomainPattern: Hashable, Sendable, CustomStringConvertible {
    case exact(DomainName)
    case subdomains(of: DomainName)

    public init(_ text: some StringProtocol) throws(DomainNameError) {
        if text.hasPrefix("*.") {
            self = .subdomains(of: try DomainName(text.dropFirst(2)))
        } else {
            self = .exact(try DomainName(text))
        }
    }

    public var name: DomainName {
        switch self {
        case .exact(let name), .subdomains(of: let name): name
        }
    }

    public func matches(_ candidate: DomainName) -> Bool {
        switch self {
        case .exact(let name): candidate == name
        case .subdomains(of: let name): candidate != name && candidate.isWithin(name)
        }
    }

    // A name the pattern matches lies at or below `candidate`, so the candidate itself is a name that exists.
    public func liesBelow(_ candidate: DomainName) -> Bool {
        switch self {
        case .exact(let name): name != candidate && name.isWithin(candidate)
        case .subdomains(of: let name): name.isWithin(candidate)
        }
    }

    public var description: String {
        switch self {
        case .exact(let name): name.text
        case .subdomains(of: let name): "*." + name.text
        }
    }
}
