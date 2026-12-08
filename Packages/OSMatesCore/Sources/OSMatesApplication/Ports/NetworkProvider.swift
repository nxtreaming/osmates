import Foundation
import OSMatesDomain

// The shared and host-only networks that VMs in different workers join (ADR-0008, ADR-0148).
public protocol NetworkProvider: Sendable {
    // Creates the network on first use; throws NetworkNameTaken when the name runs with another spec.
    func acquire(_ spec: NetworkSpec) async throws -> NetworkLease
    // The network goes once no lease or waiting request holds it (ADR-0148).
    func release(_ lease: NetworkLease) async
    // The networks it runs, by name, with the spec each was made from.
    func networks() async -> [NetworkSpec]
    // The names to make again for `uplink`: networks that follow the Mac's internet route and were made for another
    // uplink, and those whose last remake made nothing while leases still hold them (ADR-0078, amended 2026-12-08).
    func networks(notMadeFor uplink: NetworkUplink) async -> [String]
    // Makes `name` again for `uplink` once the machines on it have left it, on the subnet it had when vmnet takes it.
    // Its leases stay and name the new network, which a new lease is admitted to as any new network is. Nil when there
    // is nothing to make: no lease holds the name, or a create of it under way reads the uplink itself. Throws
    // `NetworkSetupError` when vmnet makes none; the leases then name no network until a remake or an acquire makes one.
    func remake(_ name: String, for uplink: NetworkUplink) async throws -> NetworkRemake?
}

// How a network made again for a new uplink came out.
public struct NetworkRemake: Codable, Hashable, Sendable {
    // False when vmnet refused the old subnet, as while a machine that did not leave keeps an interface on it, and
    // picked another: the guests then take new addresses.
    public var keptSubnet: Bool

    public init(keptSubnet: Bool) {
        self.keptSubnet = keptSubnet
    }
}

// What osmatesd tells a worker after it made the machine's shared network again for the Mac's new uplink: the lease of
// the new network, or why there is none (ADR-0078, amended 2026-12-08).
public struct SharedNetworkJoin: Codable, Hashable, Sendable {
    public var network: String
    public var uplink: NetworkUplink
    public var lease: NetworkLease?
    // False when the network is on another subnet, and the guest takes a new address.
    public var keptSubnet: Bool
    public var failure: String?

    public init(
        network: String, uplink: NetworkUplink, lease: NetworkLease?, keptSubnet: Bool = true, failure: String? = nil
    ) {
        self.network = network
        self.uplink = uplink
        self.lease = lease
        self.keptSubnet = keptSubnet
        self.failure = failure
    }
}

// Adapters exchange the system object behind a lease out of band, keyed by `id`.
public struct NetworkLease: Codable, Hashable, Sendable {
    public var id: UUID
    public var networkName: String

    public init(id: UUID = UUID(), networkName: String) {
        self.id = id
        self.networkName = networkName
    }
}

// A network of that name runs, or is being made, from another spec.
public struct NetworkNameTaken: Error, Equatable, Sendable {
    public var running: NetworkSpec

    public init(running: NetworkSpec) {
        self.running = running
    }
}
