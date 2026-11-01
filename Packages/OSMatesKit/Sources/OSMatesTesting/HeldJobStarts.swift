import OSMatesApplication
import OSMatesDomain

// The job queue, with starts that wait until `release(failing:)`, then fail with its error if it has one.
public actor HeldJobStarts: JobService {
    private let queue: any JobService
    private var held: [CheckedContinuation<Void, Never>]? = []
    private var failure: (any Error)?

    public init(_ queue: any JobService) {
        self.queue = queue
    }

    public var waiting: Int { held?.count ?? 0 }

    public func release(failing failure: (any Error)? = nil) {
        self.failure = failure
        let waiting = held ?? []
        held = nil
        for continuation in waiting {
            continuation.resume()
        }
    }

    public func startJob(_ request: JobRequest, media: HandedSource?) async throws -> JobStatus {
        if held != nil {
            await withCheckedContinuation { held?.append($0) }
        }
        if let failure {
            throw failure
        }
        return try await queue.startJob(request, media: media)
    }

    public func job(_ id: JobID, waiting wait: Duration) async throws -> JobStatus {
        try await queue.job(id, waiting: wait)
    }

    public func jobOutput(
        _ id: JobID, stream: GuestOutputStream, at offset: UInt64, length: Int, waiting wait: Duration
    )
        async throws -> GuestOutputChunk
    {
        try await queue.jobOutput(id, stream: stream, at: offset, length: length, waiting: wait)
    }

    public func cancelJob(_ id: JobID) async throws {
        try await queue.cancelJob(id)
    }

    public func jobs() async throws -> [JobStatus] {
        try await queue.jobs()
    }
}
