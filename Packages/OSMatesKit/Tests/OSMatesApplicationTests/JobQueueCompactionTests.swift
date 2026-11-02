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

// `osmates vm export` and Export Disk… run as a job, with the client's file as its one handed file (ADR-0147).
extension JobQueueTests {
    func exportFile() throws -> (HandedSource, URL) {
        let url = FileManager.default.temporaryDirectory.appending(path: "osmates-export-\(UUID().uuidString).img")
        try Data().write(to: url)
        return (HandedSource(HandedFile(handle: try FileHandle(forUpdating: url), name: url.lastPathComponent)), url)
    }

    @Test func exportsAsAJob() async throws {
        _ = try await stoppedMachine()
        let (file, url) = try exportFile()
        defer { try? FileManager.default.removeItem(at: url) }

        let job = try await jobs.startJob(
            .exportDisk(DiskExportRequest(machine: "dev", format: .raw)), media: file)
        #expect(job.kind == .exportDisk && job.summary == "Export disk 1 of dev as RAW" && job.machine == "dev")

        let finished = try await finished(job)
        #expect(finished.state == .succeeded)
        guard case .exported(let result) = finished.result else {
            Issue.record("\(String(describing: finished.result))")
            return
        }
        #expect(result.machine == "dev" && result.format == .raw && result.written == 1 << 20)
        #expect(try Data(contentsOf: url).count == 1 << 20)
        #expect(
            DiskExportResult.progress(7_100_000_000, of: 13_200_000_000).description
                == "Exporting the disk, 7.1 of 13.2 GB")
    }

    @Test func cancelsAnExport() async throws {
        _ = try await stoppedMachine()
        await store.holdExportClones()
        let (file, url) = try exportFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let job = try await jobs.startJob(.exportDisk(DiskExportRequest(machine: "dev")), media: file)
        for _ in 0..<200 where await store.waitingExportClones == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }

        try await jobs.cancelJob(job.id)
        await store.releaseExportClones()

        #expect(try await finished(job).state == .cancelled)
        _ = try await supervisor.startMachine(named: "dev")
    }
}
