import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Synchronization
import Testing

// Export Disk… for a shut-down machine: its progress with Cancel in the Overview's Storage, a failure reported, and
// whether the file holds the disk, which tells the app to delete a file it made (ADR-0147 point 8).
extension LibraryModelTests {
    // A file of the person's, open for writing as the save panel's file is.
    func exportFile(holding bytes: Data = Data("keep".utf8)) throws -> (HandedFile, URL) {
        let url = FileManager.default.temporaryDirectory.appending(path: "osmates-export-\(UUID().uuidString).img")
        try bytes.write(to: url)
        return (HandedFile(handle: try FileHandle(forUpdating: url), name: url.lastPathComponent), url)
    }

    @Test func exportsTheDiskIntoTheFile() async throws {
        _ = try await machine("dev")
        let model = makeModel(jobs: LosingJobs(jobs))
        let running = try await run(model)
        let (file, url) = try exportFile()
        defer { try? FileManager.default.removeItem(at: url) }

        let written = await model.exportDisk(try #require(item(model, "dev")), as: .qcow2, disk: 1, into: file)

        #expect(written && model.failure == nil)
        #expect(exporter.writes == [.qcow2])
        #expect(try Data(contentsOf: url) == Data(repeating: 0x5A, count: 1 << 20))
        #expect(item(model, "dev")?.export == nil)
        running.cancel()
    }

    @Test func showsTheExportsProgressAndCancelsIt() async throws {
        _ = try await machine("dev")
        let model = makeModel(jobs: LosingJobs(jobs))
        let running = try await run(model)
        exporter.hold(true)
        let (file, url) = try exportFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let entry = try #require(item(model, "dev"))
        #expect(entry.canExport && entry.diskCount == 1)

        let export = Task { await model.exportDisk(entry, as: .raw, disk: 1, into: file) }

        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.export?.fraction == 0.5 }
        let exporting = try #require(item(model, "dev"))
        #expect(!exporting.canExport && exporting.export?.message.contains("Exporting the disk") == true)
        await model.cancelExport(exporting)
        #expect(await export.value == false)
        #expect(model.failure == nil, "a cancel is no failure")
        #expect(exporter.cancelled == 1 && item(model, "dev")?.export == nil)
        running.cancel()
    }

    @Test func aFailedExportIsReportedAndTheFileDoesNotHoldTheDisk() async throws {
        _ = try await machine("dev")
        let model = makeModel(jobs: LosingJobs(jobs))
        let running = try await run(model)
        exporter.fillVolume(true)
        let (file, url) = try exportFile()
        defer { try? FileManager.default.removeItem(at: url) }

        let written = await model.exportDisk(try #require(item(model, "dev")), as: .raw, disk: 1, into: file)

        #expect(!written)
        #expect(model.failure?.action == .export && model.failure?.machine == "dev")
        running.cancel()
    }

    // A refused export never starts writing: the file keeps its bytes, which a replaced file of the person's keeps.
    @Test func aRefusedExportIsReported() async throws {
        let desk = try await machine("desk")
        let model = makeModel(jobs: LosingJobs(jobs))
        let running = try await run(model)
        try await runMachine(desk)
        try await eventually(timeout: .seconds(3)) { item(model, "desk")?.state == .running }
        #expect(item(model, "desk")?.canExport == false)
        let (file, url) = try exportFile()
        defer { try? FileManager.default.removeItem(at: url) }

        let written = await model.exportDisk(try #require(item(model, "desk")), as: .raw, disk: 1, into: file)

        #expect(!written && model.failure?.action == .export)
        #expect(try Data(contentsOf: url) == Data("keep".utf8))
        running.cancel()
    }

    // osmatesd no longer knows the job, as after a restart: the export is over and says why.
    @Test func aJobOsmatesdLostEndsTheExport() async throws {
        _ = try await machine("dev")
        let lost = LosingJobs(jobs)
        let model = makeModel(jobs: lost)
        let running = try await run(model)
        exporter.hold(true)
        let (file, url) = try exportFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let export = Task { await model.exportDisk(try #require(item(model, "dev")), as: .raw, disk: 1, into: file) }
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.export != nil }

        lost.lose()

        #expect(try await export.value == false)
        #expect(model.failure?.action == .export && item(model, "dev")?.export == nil)
        exporter.hold(false)
        running.cancel()
    }

    @Test func aStartOsmatesdRefusesIsReported() async throws {
        _ = try await machine("dev")
        let refusing = LosingJobs(jobs)
        refusing.refuseStarts()
        let model = makeModel(jobs: refusing)
        let running = try await run(model)
        let (file, url) = try exportFile()
        defer { try? FileManager.default.removeItem(at: url) }

        let written = await model.exportDisk(try #require(item(model, "dev")), as: .raw, disk: 1, into: file)

        #expect(!written && model.failure?.action == .export && item(model, "dev")?.export == nil)
        #expect(exporter.writes.isEmpty)
        running.cancel()
    }

    @Test func countsTheDisksAnImportBrought() async throws {
        var dev = try await machine("dev")
        dev.dataDisks = [DataDisk(file: "disk-2.img", size: 1 << 30, from: "data.vmdk")]
        try await store.update(dev)
        let model = makeModel()
        let running = try await run(model)

        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.diskCount == 2 }
        running.cancel()
    }
}

// The library's jobs with descriptors of their own, as osmatesd gets them over XPC, until osmatesd refuses new ones or
// forgets those it has. The model closes its file once the job started.
private final class LosingJobs: JobService {
    private let queue: any JobService
    private let lost = Atomic(false)
    private let refusing = Atomic(false)

    init(_ queue: any JobService) {
        self.queue = queue
    }

    func lose() {
        lost.store(true, ordering: .relaxed)
    }

    func refuseStarts() {
        refusing.store(true, ordering: .relaxed)
    }

    func startJob(_ request: JobRequest, media: HandedSource?) async throws -> JobStatus {
        if refusing.load(ordering: .relaxed) {
            media?.closeAll()
            throw ServiceError.serviceUnreachable("osmatesd is not running")
        }
        var handed = media
        handed?.files =
            try media?.files.map { file in
                let copy = dup(file.handle.fileDescriptor)
                guard copy >= 0 else { throw POSIXError(.EBADF) }
                return HandedFile(handle: FileHandle(fileDescriptor: copy, closeOnDealloc: true), name: file.name)
            } ?? []
        return try await queue.startJob(request, media: handed)
    }

    func job(_ id: JobID, waiting wait: Duration) async throws -> JobStatus {
        if lost.load(ordering: .relaxed) { throw ServiceError.noSuchJob(id.description) }
        return try await queue.job(id, waiting: wait)
    }

    func jobOutput(_ id: JobID, stream: GuestOutputStream, at offset: UInt64, length: Int, waiting wait: Duration)
        async throws -> GuestOutputChunk
    {
        try await queue.jobOutput(id, stream: stream, at: offset, length: length, waiting: wait)
    }

    func cancelJob(_ id: JobID) async throws {
        try await queue.cancelJob(id)
    }

    func jobs() async throws -> [JobStatus] {
        try await queue.jobs()
    }
}
