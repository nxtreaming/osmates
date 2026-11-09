import Foundation

// What a running machine's worker holds of its grants, none of it secret (ADR-0160): the port of the machine's listener
// in osmatesd on 127.0.0.1, the hosts whose TLS flows its filter hands there, the authority's certificate, which the
// guest is to trust, and its revocation list, which the gateway serves at the leaf's distribution point.
public struct CredentialRoutes: Codable, Hashable, Sendable {
    public static let revocationPath = "/osmates/authority.crl"
    // In the dynamic range, which IANA never assigns (RFC 6335 6), so that a `host` rule for a service on the Mac's
    // port 80 still reaches it.
    public static let revocationPort: UInt16 = 49_152

    public var port: UInt16
    public var hosts: [CredentialHost]
    public var authority: Data
    public var revocationList: Data

    public init(port: UInt16, hosts: [CredentialHost], authority: Data, revocationList: Data) {
        self.port = port
        self.hosts = hosts.sorted()
        self.authority = authority
        self.revocationList = revocationList
    }

    public func routes(_ host: CredentialHost) -> Bool {
        hosts.contains(host)
    }

    public var ports: Set<UInt16> {
        Set(hosts.map(\.port))
    }

    // On the address the guest reaches the Mac at: no name for the guest to resolve, and Schannel's fetch takes a
    // literal (RFC 5280 4.2.1.13).
    public static func revocationURL(gateway: IPAddress) -> String {
        switch gateway {
        case .ipv4: "http://\(gateway):\(revocationPort)\(revocationPath)"
        case .ipv6: "http://[\(gateway)]:\(revocationPort)\(revocationPath)"
        }
    }
}

extension EgressPolicy {
    // Where osmatesd's connection to a credential's host may arrive, as the filter lets a guest's flow arrive: never
    // the Mac's loopback or unspecified ranges or IPv6 link-local; in an allowlist, a globally reachable address or one
    // a range rule names (ADR-0086 decision 9, ADR-0153).
    public func allowsUpstream(_ address: IPAddress) -> Bool {
        if HostBoundary.isNever(address) { return false }
        if case .ipv6(let bits) = address, bits.isLinkLocal { return false }
        switch mode {
        case .blocked: return false
        case .open: return true
        case .allowlist:
            if address.isGloballyReachable { return true }
            return expandedRules.contains { rule in
                guard case .addresses(let range) = rule.destination else { return false }
                return range.contains(address)
            }
        }
    }
}

// As its text: the worker names its gateway to osmatesd so.
extension IPAddress: Codable {
    public init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let address = IPAddress(text) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "\(text) is not an address."))
        }
        self = address
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}
