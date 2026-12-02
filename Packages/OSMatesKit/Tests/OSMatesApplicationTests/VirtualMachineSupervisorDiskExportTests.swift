import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// A shut-down machine's disk goes into a file a client opened, checked as a growth is and from a clone, so that the
// machine may start meanwhile (ADR-0147 point 8).
extension VirtualMachineSupervisorTests {
    // A file of the person's with bytes in it, handed open for writing.
    func destination(named name: String = "dev.img", holding bytes: Data = Data("keep".utf8)) throws
        -> (HandedFile, URL)
    {
        let url = FileManager.default.temporaryDirectory.appending(path: "osmates-export-\(UUID().uuidString)-\(name)")
        try bytes.write(to: url)
        return (HandedFile(handle: try FileHandle(forUpdating: url), name: name), url)
    }

    @Test func exportsAStoppedMachinesDisk() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        let (file, url) = try destination()
        defer { try? FileManager.default.removeItem(at: url) }
        let job = JobID()

        let result = try await supervisor.exportDisk(
            DiskExportRequest(machine: "dev", format: .qcow2), into: file, job: job
        ) { _, _ in }

        #expect(
            result == DiskExportResult(machine: "dev", disk: 1, format: .qcow2, virtualSize: 64 << 30, written: 1 << 20)
        )
        let clones = await store.exportClones
        #expect(clones.map(\.disk) == [1] && clones.first?.job == job && clones.first?.id == machine.id)
        #expect(try Data(contentsOf: url) == Data(repeating: 0x5A, count: 1 << 20))
        #expect(exporter.writes == [.qcow2])
    }

    @Test func refusesARunningMachine() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)
        let (file, url) = try destination()
        defer { try? FileManager.default.removeItem(at: url) }

        await #expect(throws: ServiceError.exportRefused(.running(machine: "dev"))) {
            _ = try await supervisor.exportDisk(DiskExportRequest(machine: "dev"), into: file, job: JobID()) { _, _ in }
        }
        #expect(
            ServiceError.exportRefused(.running(machine: "dev")).description
                == "dev runs, and a disk is exported only while its machine is shut down. Shut it down first.")
        #expect(await store.exportClones.isEmpty)
        #expect(try Data(contentsOf: url) == Data("keep".utf8))
    }

    @Test func aSuspendedMachineIsRefusedAsSuspended() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        await store.suspend(machine.id, Self.suspension)
        let (file, url) = try destination()
        defer { try? FileManager.default.removeItem(at: url) }

        await #expect(throws: ServiceError.machineSuspended("dev")) {
            _ = try await supervisor.exportDisk(DiskExportRequest(machine: "dev"), into: file, job: JobID()) { _, _ in }
        }
        #expect(await store.exportClones.isEmpty)
    }

    @Test func refusesWhileTheDiskIsCompacted() async throws {
        let supervisor = makeSupervisor()
        let job = JobID()
        let (_, compaction) = try await compacting(supervisor, job: job)
        let (file, url) = try destination()
        defer { try? FileManager.default.removeItem(at: url) }

        await #expect(throws: ServiceError.diskBeingCompacted("dev", job: job)) {
            _ = try await supervisor.exportDisk(DiskExportRequest(machine: "dev"), into: file, job: JobID()) { _, _ in }
        }
        await store.releaseCompactions()
        _ = try await compaction.value
    }

    // osmatesd never opened the person's path, and checks the file before it empties it: one in the library keeps its
    // bytes (ADR-0147 point 8).
    @Test func refusesADestinationInTheLibraryBeforeTruncating() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        _ = try await createMachine("other", in: supervisor)
        store.placeInLibrary("disk.img")
        let (file, url) = try destination(named: "disk.img", holding: Data(repeating: 0xEE, count: 4096))
        defer { try? FileManager.default.removeItem(at: url) }

        await #expect(throws: ServiceError.exportRefused(.intoLibrary)) {
            _ = try await supervisor.exportDisk(DiskExportRequest(machine: "dev"), into: file, job: JobID()) { _, _ in }
        }
        #expect(try Data(contentsOf: url) == Data(repeating: 0xEE, count: 4096))
        #expect(await store.exportClones.isEmpty)
    }

    @Test func refusesAFileTooLargeForItsVolume() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        exporter.setVolume(
            ExportVolume(name: "USB Stick", available: 100 << 30, largestFile: (4 << 30) - 1, keepsHoles: false))
        let (file, url) = try destination()
        defer { try? FileManager.default.removeItem(at: url) }

        await #expect(throws: ServiceError.exportRefused(.tooLargeForVolume(size: 64 << 30, volume: "USB Stick"))) {
            _ = try await supervisor.exportDisk(DiskExportRequest(machine: "dev"), into: file, job: JobID()) { _, _ in }
        }
        #expect(try Data(contentsOf: url) == Data("keep".utf8), "refused before it was emptied")
        exporter.setVolume(ExportVolume(name: "USB Stick", available: 1 << 30, largestFile: nil, keepsHoles: false))
        await #expect(
            throws: ServiceError.insufficientSpace(
                needed: 64 << 30, available: 1 << 30, volume: "USB Stick", purpose: .export)
        ) {
            _ = try await supervisor.exportDisk(DiskExportRequest(machine: "dev"), into: file, job: JobID()) { _, _ in }
        }
    }

    @Test func exportsADiskAnImportBrought() async throws {
        let supervisor = makeSupervisor()
        var machine = try await createMachine(in: supervisor)
        machine.dataDisks = [
            DataDisk(file: "disk-2.img", size: 1 << 30, from: "data.vmdk"),
            DataDisk(file: "disk-3.img", size: 1 << 30, from: "logs.vmdk"),
        ]
        try await store.update(machine)
        let (file, url) = try destination()
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try await supervisor.exportDisk(
            DiskExportRequest(machine: "dev", disk: 3), into: file, job: JobID()
        ) { _, _ in }

        #expect(result.disk == 3)
        #expect(await store.exportClones.map(\.disk) == [3])
        await #expect(throws: ServiceError.exportRefused(.noDisk(machine: "dev", disk: 4, disks: 3))) {
            _ = try await supervisor.exportDisk(
                DiskExportRequest(machine: "dev", disk: 4), into: file, job: JobID()
            ) { _, _ in }
        }
    }

    @Test func refusesADestinationThatIsNotARegularFile() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        exporter.setRegularFile(false)
        let (file, url) = try destination()
        defer { try? FileManager.default.removeItem(at: url) }

        await #expect(throws: ServiceError.invalidSpecification("A disk is exported into a regular file.")) {
            _ = try await supervisor.exportDisk(DiskExportRequest(machine: "dev"), into: file, job: JobID()) { _, _ in }
        }
        #expect(await store.exportClones.isEmpty)
        #expect(try Data(contentsOf: url) == Data("keep".utf8))
    }

    // A qcow2 file takes what the disk holds and its tables, so a volume of 4 GB files takes a sparse disk's.
    @Test func aQCOW2FileIsBoundByWhatItTakes() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        exporter.setVolume(
            ExportVolume(name: "USB Stick", available: 100 << 30, largestFile: (4 << 30) - 1, keepsHoles: false))
        exporter.setNeeded(2 << 30)
        let (file, url) = try destination()
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try await supervisor.exportDisk(
            DiskExportRequest(machine: "dev", format: .qcow2), into: file, job: JobID()
        ) { _, _ in }
        #expect(result.format == .qcow2)

        exporter.setNeeded(5 << 30)
        await #expect(throws: ServiceError.exportRefused(.tooLargeForVolume(size: 5 << 30, volume: "USB Stick"))) {
            _ = try await supervisor.exportDisk(
                DiskExportRequest(machine: "dev", format: .qcow2), into: file, job: JobID()
            ) { _, _ in }
        }
    }

    @Test func refusesADiskTheMachineDoesNotHave() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        let (file, url) = try destination()
        defer { try? FileManager.default.removeItem(at: url) }

        await #expect(throws: ServiceError.exportRefused(.noDisk(machine: "dev", disk: 2, disks: 1))) {
            _ = try await supervisor.exportDisk(
                DiskExportRequest(machine: "dev", disk: 2), into: file, job: JobID()
            ) { _, _ in }
        }
    }

    // The turn ends once the clone is open, so the copy holds nothing of the machine.
    @Test func theMachineStartsWhileItsCloneIsCopied() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        let (file, url) = try destination()
        defer { try? FileManager.default.removeItem(at: url) }
        exporter.hold(true)
        let export = Task {
            try await supervisor.exportDisk(DiskExportRequest(machine: "dev"), into: file, job: JobID()) { _, _ in }
        }
        try await eventually { await store.exportClones.count == 1 }

        let status = try await supervisor.startMachine(named: "dev")
        #expect(status.id == machine.id && launcher.launched == [machine.id])

        exporter.hold(false)
        _ = try await export.value
    }

    @Test func aCancelEmptiesTheFile() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        let (file, url) = try destination()
        defer { try? FileManager.default.removeItem(at: url) }
        exporter.hold(true)
        let export = Task {
            try await supervisor.exportDisk(DiskExportRequest(machine: "dev"), into: file, job: JobID()) { _, _ in }
        }
        try await eventually { exporter.writes.count == 1 }

        export.cancel()

        await #expect(throws: CancellationError.self) { _ = try await export.value }
        #expect(exporter.cancelled == 1)
        #expect(try Data(contentsOf: url).isEmpty)
    }
}
