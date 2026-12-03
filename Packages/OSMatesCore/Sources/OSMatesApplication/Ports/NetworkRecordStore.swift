import Foundation
import OSMatesDomain

// Where osmatesd keeps the records of the library's networks with fixed addresses, outside every config.json
// (ADR-0148 point 8, amended).
public protocol NetworkRecordStore: Sendable {
    // Empty when nothing was stored yet.
    func load() throws -> NetworkRecords
    func save(_ records: NetworkRecords) throws
}
