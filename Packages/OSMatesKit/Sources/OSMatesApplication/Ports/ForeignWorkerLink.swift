import Foundation
import OSMatesDomain

// A worker whose rejoin met an osmatesd of another build announces its machine and serves `end` (ADR-0093 point 14).
public protocol ForeignWorkerLink: Sendable {
    // Until the session ends, the machine stops or osmatesd is of the worker's build again.
    func serveAsForeign(
        _ worker: @escaping @Sendable () async -> ForeignWorker, isRunning: @escaping @Sendable () async -> Bool,
        end: @escaping @Sendable (QuitWay) async throws -> Void
    ) async throws
}
