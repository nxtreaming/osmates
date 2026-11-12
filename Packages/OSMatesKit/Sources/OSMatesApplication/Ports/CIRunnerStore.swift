import Foundation
import OSMatesDomain

// Where osmatesd keeps its runner pools and the runners GitHub still has, so that a relaunch fills the slots again and
// removes what an earlier one left (ADR-0184).
public protocol CIRunnerStore: Sendable {
    // Empty when nothing was stored yet.
    func load() throws -> CIRunnerRecord
    func save(_ record: CIRunnerRecord) throws
}
