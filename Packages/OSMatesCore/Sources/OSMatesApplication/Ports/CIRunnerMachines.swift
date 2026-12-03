import Foundation
import OSMatesDomain

// What a pool's slot asks of osmatesd's machines (ADR-0184).
public protocol CIRunnerMachines: Sendable {
    // A library machine or template's system and account.
    func source(named name: String) async throws -> CIRunnerSource
    // A throwaway clone of `source` named `clone`: started, then `process`, with the variables `environment` gives
    // once the clone's agent answers, until it exits. The clone is deleted whatever happens, a cancelled run's too.
    func run(
        _ process: GuestProcessRequest, from source: String, as clone: String,
        environment: @escaping @Sendable () async throws -> [String: String]
    ) async throws -> GuestProcessState
}

public struct CIRunnerSource: Hashable, Sendable {
    public var system: GuestOperatingSystem
    public var user: String

    public init(system: GuestOperatingSystem, user: String) {
        self.system = system
        self.user = user
    }
}
