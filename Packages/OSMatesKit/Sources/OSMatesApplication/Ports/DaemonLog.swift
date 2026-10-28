import Foundation
import OSMatesDomain

// osmatesd's own entries, for the app and the person, for an account that cannot read the unified log (ADR-0100).
public protocol DaemonLog: Sendable {
    func daemonLog(since date: Date, limit: Int) async throws -> String
}
