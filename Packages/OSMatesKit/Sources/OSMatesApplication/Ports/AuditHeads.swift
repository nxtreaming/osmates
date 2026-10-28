import Foundation
import OSMatesDomain

// The trail's heads outside its files: published to the unified log and read back from it (ADR-0098 point 9).
public protocol AuditHeads: Sendable {
    func publish(_ head: AuditHead)
    // Every head an osmatesd of this user logged from `start` to `end`, each with its date and process; `end` may be
    // passed by less than a second.
    func published(from start: Date, to end: Date) async throws -> [AuditHead]
}
