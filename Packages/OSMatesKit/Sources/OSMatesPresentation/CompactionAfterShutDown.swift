import Foundation
import OSMatesApplication
import OSMatesDomain

// Windows' shut-down can wait out its servicing (ADR-0060), so the wait for the run's end is minutes long.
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
