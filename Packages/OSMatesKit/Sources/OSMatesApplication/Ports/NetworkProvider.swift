import Foundation
import OSMatesDomain

// The shared networks that VMs in different workers join (ADR-0008).
public protocol NetworkProvider: Sendable {
    // Creates the network on first use.
    func acquire(_ spec: NetworkSpec) async throws -> NetworkLease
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
