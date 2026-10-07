import Foundation
import OSMatesDomain

/// Creates and keeps the shared networks that VMs in different workers join (ADR-0008).
public protocol NetworkProvider: Sendable {
    /// Returns a lease on the network named `spec.name`, creating the network on first use.
    func acquire(_ spec: NetworkSpec) async throws -> NetworkLease
    func networkNames() async -> [String]
}

/// A machine's claim on a shared network. The network itself stays with the provider; adapters exchange the
/// system object behind a lease out of band, keyed by `id`.
public struct NetworkLease: Codable, Hashable, Sendable {
    public var id: UUID
    public var networkName: String

    public init(id: UUID = UUID(), networkName: String) {
        self.id = id
        self.networkName = networkName
    }
}
