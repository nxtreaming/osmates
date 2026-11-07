import OSMatesApplication
import OSMatesDomain

// The job queue, whose reads of a job fail with `fail(with:)`'s error until `answer()`, as when the connection to
// osmatesd ends or a restarted osmatesd no longer knows the job.
public actor FailingJobReads: JobService {
    private let queue: any JobService
    private var failure: (any Error)?
    public private(set) var failed = 0

    public init(_ queue: any JobService) {
        self.queue = queue
    }

    public func fail(with failure: any Error) {
        self.failure = failure
    }

    public func answer() {
        failure = nil
    }

    public func startJob(_ request: JobRequest, media: HandedSource?) async throws -> JobStatus {
        try await queue.startJob(request, media: media)
    }

    public func job(_ id: JobID, waiting wait: Duration) async throws -> JobStatus {
        if let failure {
            failed += 1
            throw failure
        }
        return try await queue.job(id, waiting: wait)
    }

    public func jobOutput(
        _ id: JobID, stream: GuestOutputStream, at offset: UInt64, length: Int, waiting wait: Duration
    ) async throws -> GuestOutputChunk {
        try await queue.jobOutput(id, stream: stream, at: offset, length: length, waiting: wait)
    }

    public func cancelJob(_ id: JobID) async throws {
        try await queue.cancelJob(id)
    }

    public func jobs() async throws -> [JobStatus] {
        try await queue.jobs()
    }
}
