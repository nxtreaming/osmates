import Foundation
import OSMatesDomain

// Where the clients osmatesd saw and the person's grants are kept (ADR-0077 point 4).
public protocol PermissionStore: Sendable {
    // Empty when nothing was stored yet.
    func load() throws -> PermissionBook
    // Without the grants of sessions, all at once.
    func save(_ book: PermissionBook) throws
}
