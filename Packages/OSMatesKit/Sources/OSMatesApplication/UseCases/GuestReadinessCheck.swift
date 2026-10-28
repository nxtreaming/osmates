import Foundation
import OSMatesDomain

// The verdicts of the worker's check of a guest's network and clock, in the order ADR-0078 decisions 8 and 9 give.
public enum GuestReadinessCheck {
    // How many of the Mac's name servers the guest connects to.
    public static let targetLimit = 3
    public static let dnsPort = 53

    // The Mac's name servers whose route leaves through the interface of its internet route; that also leaves out the
    // Mac's own addresses, whose route is lo0.
    public static func targets(
        servers: [IPv4Address], internet: HostRoute?, route: (IPv4Address) -> HostRoute?
    ) -> [IPv4Address] {
        guard let internet else { return [] }
        return Array(servers.filter { route($0)?.interface == internet.interface }.prefix(targetLimit))
    }

    // An IPv4 address that a network gave, not loopback or link-local.
    public static func hasAddress(_ addresses: [GuestAddress]) -> Bool {
        addresses.contains { address in
            guard let ip = IPv4Address(address.address) else { return false }
            let octets = ip.octets
            return octets[0] != 127 && !(octets[0] == 169 && octets[1] == 254) && ip.value != 0
        }
    }

    public static func network(
        addresses: [GuestAddress], internet: HostRoute?, servers: [IPv4Address], targets: [IPv4Address],
        check: NetworkCheck, route: (IPv4Address) -> HostRoute?
    ) -> GuestNetwork {
        guard hasAddress(addresses) else { return .noAddress }
        guard let internet else { return .isolated(reason: "the Mac is not connected to a network") }
        if !targets.isEmpty, check.probes.allSatisfy({ $0.outcome == .timedOut || $0.outcome == .unreachable }) {
            let names = targets.map(\.description).joined(separator: ", ")
            return .isolated(
                reason: "the guest reached none of the Mac's name servers (\(names)) on the Mac's way to the "
                    + "internet, through \(internet)")
        }
        if !check.lookups.contains(where: { $0.outcome == .answered }) {
            guard !check.lookups.isEmpty else { return .noDNS(reason: "the guest has no name server") }
            let outcomes = check.lookups.map { lookup in
                switch lookup.outcome {
                case .answered: "\(lookup.server) answered"
                case .failed: "\(lookup.server) failed" + (lookup.rcode.map { " (response code \($0))" } ?? "")
                case .timedOut: "\(lookup.server) did not answer"
                case .unreachable: "\(lookup.server) was unreachable"
                }
            }
            return .noDNS(reason: "none of the guest's name servers answered: " + outcomes.joined(separator: ", "))
        }
        guard targets.isEmpty else { return .connected }
        if internet.isTunnel {
            return .tunnelUnchecked(interface: internet.interface)
        }
        guard let behind = servers.lazy.compactMap(route).first else {
            return .unchecked(reason: "the Mac has no name server")
        }
        return .unchecked(reason: "the Mac's name servers are behind \(behind)")
    }

    // `sentAt` and `receivedAt` bracket the request that read `guestTime`; half its round trip is how uncertain the
    // offset is.
    // The agent's error when the set failed stays apart from OSMates' reason (ADR-0102).
    public static func clock(guestTime: Date?, sentAt: Date, receivedAt: Date, setError: String?) -> GuestClock {
        guard let guestTime else {
            return setError.map { .drifted(offsetMilliseconds: nil, reason: "it could not be set", setError: $0) }
                ?? .unchecked(reason: "the guest agent does not report its time")
        }
        let roundTrip = receivedAt.timeIntervalSince(sentAt)
        let midpoint = sentAt.addingTimeInterval(roundTrip / 2)
        let offset = guestTime.timeIntervalSince(midpoint)
        let milliseconds = Int((offset * 1000).rounded())
        if let setError {
            return .drifted(offsetMilliseconds: milliseconds, reason: "it could not be set", setError: setError)
        }
        let tolerance = GuestClock.tolerance / .seconds(1) + max(roundTrip, 0) / 2
        guard abs(offset) <= tolerance else {
            return .drifted(
                offsetMilliseconds: milliseconds,
                reason: "it differs from the Mac's after it was set, as when the guest's own time service moved it")
        }
        return .synced(offsetMilliseconds: milliseconds)
    }
}
