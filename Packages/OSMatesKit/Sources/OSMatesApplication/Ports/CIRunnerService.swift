import Foundation
import OSMatesDomain

// The person's runner pools, as the command line reaches them (ADR-0184).
public protocol CIRunnerService: Sendable {
    func ciRunners() async throws -> [CIRunnerPoolStatus]
    func addCIRunner(_ pool: CIRunnerPool) async throws -> CIRunnerPoolStatus
    // Once every slot's clone and runner are gone.
    func removeCIRunner(named name: String) async throws -> CIRunnerPoolStatus
}
