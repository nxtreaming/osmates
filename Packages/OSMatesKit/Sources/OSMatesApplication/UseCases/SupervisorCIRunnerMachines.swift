import Foundation
import OSMatesDomain

// A pool's slots as osmatesd's throwaway runs: a run clone that the run deletes on every path and that the next
// osmatesd deletes when this one ends first (ADR-0033, ADR-0124 point 9, ADR-0184). A macOS clone waits for one of the
// two macOS places, as a start with `queue` does (ADR-0104).
public struct SupervisorCIRunnerMachines: CIRunnerMachines {
    private let supervisor: VirtualMachineSupervisor
    private let runs: DisposableRun

    public init(supervisor: VirtualMachineSupervisor, host: any HostFileSystem, startTimeout: Duration = .seconds(180))
    {
        self.supervisor = supervisor
        runs = DisposableRun(service: supervisor, host: host, startTimeout: startTimeout)
    }

    public func source(named name: String) async throws -> CIRunnerSource {
        guard let machine = try await supervisor.info(of: name, includingSpace: false).configuration else {
            throw ServiceError.noSuchMachine(name)
        }
        return CIRunnerSource(system: machine.operatingSystem, user: machine.account.user)
    }

    // GitHub keeps the job's log, so the runner's own output goes nowhere.
    public func run(
        _ process: GuestProcessRequest, from source: String, as clone: String,
        environment: @escaping @Sendable () async throws -> [String: String]
    ) async throws -> GuestProcessState {
        let result = try await runs.perform(
            RunRequest(source: source, process: process, queue: true), named: clone,
            preparing: { _, process in
                var prepared = process
                prepared.environment.merge(try await environment()) { _, given in given }
                return prepared
            },
            progress: { _ in }, output: { _, _ in })
        return result.exit
    }
}
