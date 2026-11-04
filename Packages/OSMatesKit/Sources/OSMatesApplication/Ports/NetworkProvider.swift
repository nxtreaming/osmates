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
