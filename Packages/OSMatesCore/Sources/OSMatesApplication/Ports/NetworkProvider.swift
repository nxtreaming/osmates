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
    // Also the names whose last remake failed while leases still hold them, so the next read tries again.
    func networks(notMadeFor uplink: NetworkUplink) async -> [String]
    // Nil when no lease holds the name or a create of it is under way. Throws `NetworkSetupError` when vmnet makes none.
    func remake(_ name: String, for uplink: NetworkUplink) async throws -> NetworkRemake?
}

public struct NetworkRemake: Codable, Hashable, Sendable {
    // False when vmnet refused the old subnet, as while a machine that didn't leave keeps an interface on it.
    public var keptSubnet: Bool

    public init(keptSubnet: Bool) {
        self.keptSubnet = keptSubnet
    }
}

// The lease of the shared network osmatesd made again, or why there is none (ADR-0078, amended 2026-12-08).
public struct SharedNetworkJoin: Codable, Hashable, Sendable {
    public var network: String
    public var uplink: NetworkUplink
    public var lease: NetworkLease?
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
