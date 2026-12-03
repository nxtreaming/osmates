import Foundation
import OSMatesDomain

// What the organization set for OSMates through its MDM (ADR-0195). osmatesd's and the worker's source reads the
// managed preferences of the app's domain; the app, the command line and MCP ask osmatesd over XPC.
public protocol ManagedPolicySource: Sendable {
    func managedPolicy() async throws -> ManagedPolicy
}
