import Foundation
import OSMatesApplication
import OSMatesDomain

// Run jobs as osmatesd's queue runs them, without machines: each makes a clone of its source, ends as the source's
// script says, and deletes its clone at its end whether it passed, failed or was cancelled (ADR-0124, ADR-0185).
public actor FakeRunJobs: JobService {
    public enum Script: Sendable {
        case exits(Int32, stdout: String = "", stderr: String = "")
        // The run fails in that step, and its clone goes.
        case fails(ServiceError, at: RunStep)
        // The run goes on until `release(_:with:)` or a cancel.
        case holds
        // The program exits 0, but the clone could not be deleted.
        case keepsClone
    }

    private struct Job {
        var status: JobStatus
        var request: RunRequest
        var clone: String
        var output: [GuestOutputStream: Data] = [:]
    }

    private let scripts: [String: Script]
    private let systems: [String: GuestOperatingSystem]
    private let memory: [String: UInt64]
    private var refusals: [String: ServiceError] = [:]
    private var jobsByID: [JobID: Job] = [:]
    private var order: [JobID] = []

    public private(set) var clones: Set<String> = []
    public private(set) var started: [String] = []
    public private(set) var cancelled: [String] = []
    public private(set) var peak = 0
    public private(set) var peakMacOS = 0
    public private(set) var peakMemory: UInt64 = 0

    public init(
        scripts: [String: Script] = [:], systems: [String: GuestOperatingSystem] = [:], memory: [String: UInt64] = [:]
    ) {
        self.scripts = scripts
        self.systems = systems
        self.memory = memory
    }

    public func refuseStarts(of source: String, with error: ServiceError) {
        refusals[source] = error
    }

    // The sources whose runs go on.
    public var running: [String] {
        order.compactMap { id in jobsByID[id].flatMap { $0.status.state == .running ? $0.request.source : nil } }
    }

    public func release(_ source: String, with script: Script) {
        for id in order where jobsByID[id]?.request.source == source && jobsByID[id]?.status.state == .running {
            end(id, as: script)
        }
    }

    public func requests(of source: String) -> [RunRequest] {
        order.compactMap { jobsByID[$0] }.filter { $0.request.source == source }.map(\.request)
    }

    public func startJob(_ request: JobRequest, media: HandedSource?) async throws -> JobStatus {
        guard case .run(let run) = request, let source = run.source else {
            throw ServiceError.invalidInput("FakeRunJobs starts named runs only.")
        }
        if let refusal = refusals[source] { throw refusal }
        let id = JobID()
        let now = Date.now
        let clone = "\(source)-run-\(String(format: "%08x", order.count))"
        var status = JobStatus(
            id: id, kind: .run, summary: request.summary, machine: source, createdAt: now, updatedAt: now)
        status.steps = [JobStep(.clone, started: now, ended: now), JobStep(.start, started: now)]
        jobsByID[id] = Job(status: status, request: run, clone: clone)
        order.append(id)
        clones.insert(clone)
        started.append(source)
        measure()
        switch scripts[source] ?? .exits(0) {
        case .holds:
            break
        case let script:
            end(id, as: script)
        }
        return jobsByID[id]?.status ?? status
    }

    public func job(_ id: JobID, waiting wait: Duration) async throws -> JobStatus {
        let deadline = ContinuousClock.now + wait
        while true {
            guard let job = jobsByID[id] else { throw ServiceError.noSuchJob(id.description) }
            if job.status.state.isFinal || ContinuousClock.now >= deadline { return job.status }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    public func jobOutput(
        _ id: JobID, stream: GuestOutputStream, at offset: UInt64, length: Int, waiting wait: Duration
    ) async throws -> GuestOutputChunk {
        guard let job = jobsByID[id] else { throw ServiceError.noSuchJob(id.description) }
        let data = job.output[stream] ?? Data()
        let start = Int(min(offset, UInt64(data.count)))
        let end = min(data.count, start + length)
        return GuestOutputChunk(
            data: data.subdata(in: start..<end), offset: UInt64(start),
            isEnd: job.status.state.isFinal && end == data.count)
    }

    public func cancelJob(_ id: JobID) async throws {
        guard let job = jobsByID[id] else { throw ServiceError.noSuchJob(id.description) }
        guard job.status.state == .running else { return }
        cancelled.append(job.request.source ?? "")
        var status = job.status
        close(&status, with: [.delete])
        status.state = .cancelled
        jobsByID[id]?.status = status
        clones.remove(job.clone)
    }

    public func jobs() async throws -> [JobStatus] {
        order.compactMap { jobsByID[$0]?.status }
    }

    private func end(_ id: JobID, as script: Script) {
        guard var job = jobsByID[id] else { return }
        let planned = RunStep.planned(for: job.request).filter { $0 != .clone && $0 != .start }
        switch script {
        case .exits(let code, let stdout, let stderr):
            close(&job.status, with: planned)
            job.output = [.standardOutput: Data(stdout.utf8), .standardError: Data(stderr.utf8)]
            job.status.state = .succeeded
            job.status.result = .run(
                RunResult(
                    clone: job.clone, machine: VirtualMachineID(),
                    exit: GuestProcessState(isRunning: false, exitCode: code), copiedOut: []))
            clones.remove(job.clone)
        case .keepsClone:
            close(&job.status, with: planned)
            let last = (job.status.steps?.count ?? 1) - 1
            job.status.steps?[last].problem = "\(job.clone) could not be stopped and deleted: it did not stop."
            job.status.state = .succeeded
            job.status.result = .run(
                RunResult(
                    clone: job.clone, machine: VirtualMachineID(),
                    exit: GuestProcessState(isRunning: false, exitCode: 0), copiedOut: []))
        case .fails(let error, let step):
            let before = RunStep.planned(for: job.request).prefix { $0 != step }.filter { planned.contains($0) }
            close(&job.status, with: before.filter { $0 != .delete } + (step == .start ? [] : [step]) + [.delete])
            job.status.state = .failed
            job.status.failure = ServiceFailure(explanation: Explanation(error))
            clones.remove(job.clone)
        case .holds:
            return
        }
        jobsByID[id] = job
    }

    // The open step ends, then each of `steps` begins and ends.
    private func close(_ status: inout JobStatus, with steps: [RunStep]) {
        let now = Date.now
        var log = status.steps ?? []
        if let last = log.indices.last, log[last].ended == nil {
            log[last].ended = now
        }
        log += steps.map { JobStep($0, started: now, ended: now) }
        status.steps = log
        status.updatedAt = now
    }

    private func measure() {
        let running = self.running
        peak = max(peak, running.count)
        peakMacOS = max(peakMacOS, running.count { systems[$0] == .macOS })
        peakMemory = max(peakMemory, running.reduce(0) { $0 + (memory[$1] ?? 0) })
    }
}
