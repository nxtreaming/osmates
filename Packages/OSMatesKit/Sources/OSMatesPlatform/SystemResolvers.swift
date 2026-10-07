import Foundation
import OSMatesApplication
import OSMatesDomain
import SystemConfiguration

/// The host's DNS servers, from the system configuration store (`State:/Network/Global/DNS`), as `scutil --dns`
/// shows them.
public struct SystemResolvers: HostResolvers {
    public init() {}

    public func nameservers() -> [IPv4Address] {
        guard let store = SCDynamicStoreCreate(nil, "com.osmates.OSMates" as CFString, nil, nil),
            let value = SCDynamicStoreCopyValue(store, "State:/Network/Global/DNS" as CFString) as? [String: Any],
            let servers = value[kSCPropNetDNSServerAddresses as String] as? [String]
        else { return [] }
        return Self.reachableFromGuests(servers.compactMap(IPv4Address.init))
    }

    /// Leaves out addresses a guest cannot reach through NAT: the host's own loopback and link-local addresses.
    static func reachableFromGuests(_ servers: [IPv4Address]) -> [IPv4Address] {
        servers.filter { address in
            let octets = address.octets
            return octets[0] != 127 && octets[0] != 0 && !(octets[0] == 169 && octets[1] == 254)
        }
    }
}
