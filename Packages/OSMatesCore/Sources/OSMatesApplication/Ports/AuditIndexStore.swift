import Foundation

// The machines of each file of the trail that osmatesd closed or read whole, kept apart from the trail: a summary can
// always be read again from its file (ADR-0098 point 10).
public protocol AuditIndexStore: Sendable {
    // By the trail file's name; one that cannot be read is left out.
    func summaries() throws -> [String: AuditFileMachines]
    func save(_ summary: AuditFileMachines, of file: String) throws
    func remove(_ file: String) throws
}
