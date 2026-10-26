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

// `osmates vm set --disk`, vm_grow_disk and the Storage pane grow a stopped machine's disk as a job (ADR-0088).
extension JobQueueTests {
    @Test func growsADiskAsAJob() async throws {
        let machine = try await stoppedMachine()
        await store.holdGrowths()

        let job = try await jobs.startJob(.growDisk(machine: "dev", size: 12 << 30))
        #expect(job.kind == .growDisk && job.summary == "Grow the disk of dev to 12 GiB" && job.machine == "dev")
        var status = job
        for _ in 0..<200 where status.progress?.fraction != 0.5 {
            status = try await jobs.job(job.id, waiting: .milliseconds(20))
        }
        #expect(
            status.progress == JobProgress(fraction: 0.5, message: "Moving macOS' recovery container to the disk's end")
        )
        await store.releaseGrowths()

        let finished = try await finished(job)
        #expect(finished.state == .succeeded)
        guard case .diskGrowth(let growth) = finished.result else {
            Issue.record("\(String(describing: finished.result))")
            return
        }
        #expect(growth.before == 8 << 30 && growth.after == 12 << 30 && !growth.askedGuestAgain)
        #expect(await store.growths.map(\.machine) == [machine.id])
        #expect(try await supervisor.info(of: "dev").configuration?.diskSize == 12 << 30)
    }

    // Before the grown image takes the disk's place: the disk keeps its size, and the machine is free again.
    @Test func cancelsAGrowth() async throws {
        let machine = try await stoppedMachine()
        await store.holdGrowths()
        let job = try await jobs.startJob(.growDisk(machine: "dev", size: 12 << 30))
        for _ in 0..<200 where await store.heldGrowthCount == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }

        try await jobs.cancelJob(job.id)

        #expect(try await finished(job).state == .cancelled)
        let configuration = try await supervisor.info(of: "dev").configuration
        #expect(configuration?.diskSize == 8 << 30 && configuration?.partitionGrowth == nil)
        #expect(await store.configurations[machine.id]?.diskSize == 8 << 30)
        _ = try await supervisor.startMachine(named: "dev")
    }

    @Test func failsAGrowthWithTheReason() async throws {
        _ = try await stoppedMachine()

        let job = try await jobs.startJob(.growDisk(machine: "dev", size: 4 << 30))

        let failed = try await finished(job)
        #expect(failed.state == .failed)
        #expect(
            failed.failure?.description
                == "A disk only grows: dev's is 8 GiB. Revert to a snapshot from before to get a smaller one.")
        #expect(await store.growths.isEmpty)
    }
}
