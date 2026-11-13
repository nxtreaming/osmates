import Foundation
import OSMatesApplication
import OSMatesDomain

// The organization's images as osmatesd would list them, and the logins each listing was given (ADR-0197).
public final class FakeOrganizationImages: OrganizationImageService {
    private let state: Locked<(list: ImageRepositoryList, listing: OrganizationImageListing?, failure: ServiceError?)>
    private let given = Locked<[[String: RegistryCredential]]>([])

    public init(list: ImageRepositoryList, images: [OrganizationImage] = [], problems: [ImageRepositoryProblem] = []) {
        state = Locked((list, OrganizationImageListing(repositories: list, images: images, problems: problems), nil))
    }

    public func fail(with error: ServiceError) {
        state.withLock { $0.failure = error }
    }

    public var credentials: [[String: RegistryCredential]] {
        given.value
    }

    public func imageRepositories() throws -> ImageRepositoryList {
        state.value.list
    }

    public func setImageRepositories(_ repositories: [RegistryReference]) throws -> ImageRepositoryList {
        state.withLock { state in
            state.list.repositories = repositories.map(\.description)
            return state.list
        }
    }

    public func organizationImages(credentials: [String: RegistryCredential]) throws -> OrganizationImageListing {
        given.withLock { $0.append(credentials) }
        let current = state.value
        if let failure = current.failure { throw failure }
        return current.listing ?? OrganizationImageListing(repositories: current.list, images: [], problems: [])
    }
}

// Pull jobs that end as a script says: a pull makes nothing here, and its result names `template`, which the test
// made in the library beforehand. Every other job is refused.
public actor FakePullJobs: JobService {
    public private(set) var pulls: [ImagePullRequest] = []
    public private(set) var cancelled: [JobID] = []
    private var statuses: [JobID: JobStatus] = [:]
    private let template: MachineDetails?
    private let failure: ServiceError?

    public init(template: MachineDetails? = nil, failure: ServiceError? = nil) {
        self.template = template
        self.failure = failure
    }

    public func startJob(_ request: JobRequest, media: HandedSource?) throws -> JobStatus {
        guard case .pullTemplate(let pull) = request else { throw ServiceError.invalidInput("not a pull") }
        pulls.append(pull)
        let id = JobID()
        var status = JobStatus(
            id: id, kind: .pullTemplate, summary: request.summary, machine: request.machine,
            progress: JobProgress(fraction: 0, message: "Reading"))
        statuses[id] = status
        if let failure {
            status.state = .failed
            status.failure = ServiceFailure(explanation: Explanation(failure))
        } else if let template {
            status.state = .succeeded
            status.progress = JobProgress(fraction: 1, message: "Pulled")
            status.result = .pulled(
                ImagePullResult(
                    template: template, reference: pull.reference.description,
                    digest: pull.reference.digest?.description ?? "", chunks: 1, downloadedChunks: 1,
                    downloadedBytes: 1, elapsed: Milliseconds(1)))
        }
        statuses[id] = status
        return status
    }

    public func job(_ id: JobID, waiting wait: Duration) throws -> JobStatus {
        guard let status = statuses[id] else { throw ServiceError.invalidInput("no such job") }
        return status
    }

    public func jobOutput(
        _ id: JobID, stream: GuestOutputStream, at offset: UInt64, length: Int, waiting wait: Duration
    ) throws -> GuestOutputChunk {
        throw ServiceError.invalidInput("no output")
    }

    public func cancelJob(_ id: JobID) {
        cancelled.append(id)
        statuses[id]?.state = .cancelled
    }

    public func jobs() -> [JobStatus] {
        Array(statuses.values)
    }
}
