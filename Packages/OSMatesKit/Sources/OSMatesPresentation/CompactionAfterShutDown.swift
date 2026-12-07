import Foundation
import OSMatesApplication
import OSMatesDomain

// Shut Down and Compact, which a refusal for a disk that may stall Windows offers (ADR-0053): once the shut-down the
// caller asked for has ended the run, osmatesd compacts the disk as a job the library follows. Windows' shut-down waits
// out its servicing (ADR-0060), so the wait is long.
enum CompactionAfterShutDown {
    static func start(
        of machine: String, named name: String, service: any VirtualMachineService, jobs: any JobService,
        waiting wait: Duration, every retry: Duration
    ) async throws -> JobStatus {
        let deadline = ContinuousClock.now + wait
        while !(try await service.info(of: machine).status.state.isFinal) {
            guard ContinuousClock.now < deadline else { throw ServiceError.compactingRunningMachine(name) }
            try await Task.sleep(for: retry)
        }
        return try await jobs.startJob(.compactDisk(machine: machine), media: nil)
    }
}
