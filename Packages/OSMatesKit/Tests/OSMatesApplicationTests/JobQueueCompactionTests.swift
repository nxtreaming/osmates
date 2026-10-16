import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// `osmates vm compact` and Compact Disk… run as a job with progress and cancel (ADR-0053).
extension JobQueueTests {
    func stoppedMachine(_ name: String = "dev") async throws -> MachineConfiguration {
        try await supervisor.createMachine(
            MachineRequest(name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
    }

    @Test func compactsAsAJobWithProgress() async throws {
        let machine = try await stoppedMachine()
        await store.holdCompactions()

        let job = try await jobs.startJob(.compactDisk(machine: "dev"))
        #expect(job.kind == .compactDisk && job.summary == "Compact the disk of dev" && job.machine == "dev")
        var status = job
        for _ in 0..<200 where status.progress?.fraction != 0.5 {
            status = try await jobs.job(job.id, waiting: .milliseconds(20))
        }
        #expect(status.progress == JobProgress(fraction: 0.5, message: "Compacting the disk of dev"))
        await store.releaseCompactions()

        let finished = try await finished(job)
        #expect(finished.state == .succeeded)
        guard case .compaction(let compaction) = finished.result else {
            Issue.record("\(String(describing: finished.result))")
            return
        }
        #expect(compaction.extentsBefore == 300_000 && compaction.extentsAfter == 60_000)
        #expect(compaction.bytesWritten == 50 << 30)
        #expect(await store.compactions == [machine.id])
    }

    // The machine is free again once the job fails.
    @Test func failsACompaction() async throws {
        _ = try await stoppedMachine()
        let refusal = ServiceError.insufficientSpace(
            needed: 51 << 30, available: 40 << 30, volume: "Macintosh HD", purpose: .compaction)
        await store.setCompactionFailure(refusal)

        let job = try await jobs.startJob(.compactDisk(machine: "dev"))

        let failed = try await finished(job)
        #expect(failed.state == .failed)
        #expect(failed.failure?.description == refusal.description)
        _ = try await supervisor.startMachine(named: "dev")
    }

    @Test func cancelsACompaction() async throws {
        _ = try await stoppedMachine()
        await store.holdCompactions()
        let job = try await jobs.startJob(.compactDisk(machine: "dev"))
        for _ in 0..<200 where await store.compactions.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }

        try await jobs.cancelJob(job.id)

        #expect(try await finished(job).state == .cancelled)
        _ = try await supervisor.startMachine(named: "dev")
    }
}
