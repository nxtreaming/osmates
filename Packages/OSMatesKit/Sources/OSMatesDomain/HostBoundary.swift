import Foundation

// The Mac's loopback and unspecified ranges, which no link may carry (RFC 1122 3.2.1.3, RFC 6890, ADR-0153).
public enum HostBoundary {
    public static let neverRanges: [IPRange] = ["0.0.0.0/8", "127.0.0.0/8", "::/127", "::ffff:0:0/96"].map(known)

    static let loopbackRules: [IPRange] = ["127.0.0.0/8", "::1/128", "::ffff:127.0.0.0/104"].map(known)
    static let unspecifiedRules: [IPRange] = ["0.0.0.0/8", "::/128", "::ffff:0.0.0.0/104"].map(known)

    // The ranges above, and interface-local multicast (ffX1::/16), which serves loopback alone (RFC 4291 2.7).
    public static func isNever(_ address: IPAddress) -> Bool {
        if case .ipv6(let address) = address, address.bytes[0] == 0xFF, address.bytes[1] & 0x0F == 1 { return true }
        return neverRanges.contains { $0.contains(address) }
    }

    // A rule over the Mac's loopback or the unspecified addresses; a wider range stays a rule.
    public static func ruleRefusal(_ range: IPRange) -> EgressRuleError? {
        func within(_ outer: IPRange) -> Bool {
            outer.prefixLength <= range.prefixLength && outer.contains(range.address)
        }
        let text = range.isIPv6 ? "[\(range)]" : range.description
        if loopbackRules.contains(where: within) { return .loopback(text) }
        if unspecifiedRules.contains(where: within) { return .notADestination(text) }
        return nil
    }

    private static func known(_ text: String) -> IPRange {
        guard let range = IPRange(text) else { preconditionFailure("\(text) is a range") }
        return range
    }
}

// Where a guest's packet goes as the Mac sees it.
public enum HostDestination: Hashable, Sendable {
    case never
    case host
    case elsewhere
}

// The Mac's addresses from its interfaces and the network's gateways, which `host` means (ADR-0153 points 6 and 7).
public struct HostAddresses: Hashable, Sendable {
    public let interfaces: [HostInterfaceRange]
    public let gateways: [IPAddress]
    // Addresses of loopback interfaces outside fe80::/10, which lo0 aliases add.
    public let loopback: Set<IPAddress>
    // Every other address the Mac holds, outside IPv6 link-local, and the gateways.
    public let mac: Set<IPAddress>

    public init(_ interfaces: [HostInterfaceRange], gateways: [IPAddress] = []) {
        self.interfaces = interfaces
        self.gateways = gateways
        var loopback: Set<IPAddress> = []
        var mac: Set<IPAddress> = []
        for entry in interfaces {
            if case .ipv6(let address) = entry.address, address.isLinkLocal { continue }
            if entry.isLoopback {
                loopback.insert(entry.address)
            } else {
                mac.insert(entry.address)
            }
        }
        for gateway in gateways where !loopback.contains(gateway) {
            mac.insert(gateway)
        }
        self.loopback = loopback
        self.mac = mac.subtracting(loopback)
    }

    // An address alone, as a DNS answer names it: an IPv6 link-local one is no one's in particular.
    public func classify(_ address: IPAddress) -> HostDestination {
        if HostBoundary.isNever(address) || loopback.contains(address) { return .never }
        return mac.contains(address) ? .host : .elsewhere
    }

    // XNU scopes IPv6 link-local by arrival interface: such a destination is the Mac's only at its MAC.
    public func classifyFrame(_ address: IPAddress, toMacMAC: Bool) -> HostDestination {
        if case .ipv6(let bits) = address, bits.isLinkLocal { return toMacMAC ? .host : .elsewhere }
        return classify(address)
    }

    // Every broadcast form XNU takes for the bridge (in.c in_ifinit, in_broadcast), less the Mac's own addresses.
    public func bridgeBroadcasts(holding gateway: IPv4Address, subnet: IPRange?) -> Set<UInt32> {
        var forms: Set<UInt32> = []
        func add(_ value: UInt32, prefixLength: Int, reported: IPv4Address?) {
            let mask = prefixLength == 0 ? 0 : UInt32.max << UInt32(32 - min(prefixLength, 32))
            let classful: UInt32 =
                value >> 31 == 0 ? 0xFF00_0000 : value >> 30 == 2 ? 0xFFFF_0000 : 0xFFFF_FF00
            let network = classful & mask
            forms.formUnion([value | ~mask, value & mask, value | ~network, value & network])
            if let reported { forms.insert(reported.value) }
        }
        let bridges = Set(interfaces.filter { $0.address == .ipv4(gateway) }.map(\.interface))
        for entry in interfaces where bridges.contains(entry.interface) {
            guard case .ipv4(let address) = entry.address else { continue }
            add(address.value, prefixLength: entry.prefixLength, reported: entry.broadcast)
        }
        if let subnet, case .ipv4 = subnet.address {
            add(gateway.value, prefixLength: subnet.prefixLength, reported: nil)
        }
        for entry in interfaces {
            if case .ipv4(let address) = entry.address { forms.remove(address.value) }
        }
        for case .ipv4(let address) in gateways { forms.remove(address.value) }
        return forms
    }
}

// A successful read, numbered so an older one never undoes a newer one (ADR-0153 point 7).
public struct HostAddressRead: Hashable, Sendable {
    public var sequence: UInt64
    public var interfaces: [HostInterfaceRange]

    public init(sequence: UInt64, interfaces: [HostInterfaceRange]) {
        self.sequence = sequence
        self.interfaces = interfaces
    }
}
