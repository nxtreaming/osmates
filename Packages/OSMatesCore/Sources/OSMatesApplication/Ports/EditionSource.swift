import Foundation
import OSMatesDomain

// What this Mac may run. osmatesd composes one source and decides; the app, the command line and MCP ask it over XPC
// (ADR-0164 point 3). A source never waits on the network.
public protocol EditionSource: Sendable {
    func entitlement() async throws -> Entitlement
}
