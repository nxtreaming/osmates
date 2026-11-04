import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesStorage
import Testing

// A suspension is staged, committed by a rename and read back from the bundle; a revert, a discard and a delete end
// it, and a clone leaves it behind (ADR-0064).
extension FileMachineStoreTests {
    static let suspension = Suspension(
        savedAt: Date(timeIntervalSince1970: 1_790_000_100), hostBuild: "Version 27.0.1 (Build 26A434)", bytes: 4096,
        flushed: true, networkPath: .direct)

    // As a worker leaves it: the saved state under the staged name, then the record and the rename.
    func suspend(_ bundle: MachineBundle) throws {
        let suspensions = FileSuspensionStore()
        try suspensions.stage(bundle.suspension)
        try Data(repeating: 7, count: 4096).write(to: bundle.suspension.staged.savedState.memory)
        // As MemoryImage writes it.
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: bundle.suspension.staged.savedState.memory.path)
        try Data("state".utf8).write(to: bundle.suspension.staged.savedState.machineState)
        try suspensions.commit(Self.suspension, to: bundle.suspension)
    }

    @Test func readsBackACommittedSuspension() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        #expect(try await store.suspension(of: configuration.id) == nil)

        try suspend(bundle)

        #expect(try await store.suspension(of: configuration.id) == Self.suspension)
        #expect(!FileManager.default.fileExists(atPath: bundle.suspension.staged.url.path))
        let mode = try FileManager.default.attributesOfItem(atPath: bundle.suspension.record.path)[.posixPermissions]
        #expect((mode as? NSNumber)?.intValue == 0o600)
    }

    @Test func aCommitDoesNotReplaceASuspension() async throws {
        let bundle = try await store.create(configuration(), rootDiskFrom: baseImage, seed: seed)
        try suspend(bundle)
        let suspensions = FileSuspensionStore()
        try suspensions.stage(bundle.suspension)

        #expect(throws: (any Error).self) { try suspensions.commit(Self.suspension, to: bundle.suspension) }
    }

    @Test func aStagedSaveIsNoSuspension() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try FileSuspensionStore().stage(bundle.suspension)

        #expect(try await store.suspension(of: configuration.id) == nil)
        try await store.discardSuspension(of: configuration.id)
        #expect(!FileManager.default.fileExists(atPath: bundle.suspension.staged.url.path))
    }

    @Test func aResumeTakesTheSuspensionAwayAtOnce() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try suspend(bundle)

        try FileSuspensionStore().discard(bundle.suspension)

        #expect(try await store.suspension(of: configuration.id) == nil)
        #expect(!FileManager.default.fileExists(atPath: bundle.suspension.url.path))
    }

    // Gigabytes of memory leave at the trash's throttled I/O, and an ended worker's leftovers are osmatesd's to remove
    // (ADR-0053).
    @Test func aResumeDiscardsThroughTheLibrarysTrash() async throws {
        let bundle = try await store.create(configuration(), rootDiskFrom: baseImage, seed: seed)
        try suspend(bundle)

        try FileSuspensionStore().discard(bundle.suspension)

        let inBundle = try FileManager.default.contentsOfDirectory(atPath: bundle.url.path)
        #expect(!inBundle.contains { $0.contains("suspended") }, "\(inBundle)")
        #expect(try await emptied(store.trash.folder))
    }

    @Test func aSpecFilesSuspensionGoesThroughATrashBesideIt() async throws {
        let folder = root.appending(path: "spec", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let place = SuspensionFiles(url: folder.appending(path: "suspended", directoryHint: .isDirectory))
        let suspensions = FileSuspensionStore()
        try suspensions.stage(place)
        try suspensions.commit(Self.suspension, to: place)

        try suspensions.discard(place)

        #expect(!FileManager.default.fileExists(atPath: place.url.path))
        #expect(try await emptied(folder.appending(path: LibraryTrash.folderName)))
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: LibraryTrash.folderName).path))
    }

    // A record a later build no longer decodes is not taken for no suspension (ADR-0064).
    @Test func aRecordItCannotDecodeIsAnError() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try suspend(bundle)
        try Data(#"{"savedAt": "2026-10-26T09:12:40Z"}"#.utf8).write(to: bundle.suspension.record)

        await #expect(throws: StorageError.self) { try await store.suspension(of: configuration.id) }
    }

    func emptied(_ trash: URL) async throws -> Bool {
        for _ in 0..<1000 {
            if ((try? FileManager.default.contentsOfDirectory(atPath: trash.path)) ?? []).isEmpty { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    @Test func discardsASuspension() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try suspend(bundle)

        try await store.discardSuspension(of: configuration.id)

        #expect(try await store.suspension(of: configuration.id) == nil)
        #expect(!FileManager.default.fileExists(atPath: bundle.suspension.url.path))
    }

    @Test func revertDiscardsTheSuspension() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let record = try await snapshot("clean", of: configuration)
        try suspend(bundle)

        try await store.revert(configuration.id, to: record.id)

        #expect(try await store.suspension(of: configuration.id) == nil)
    }

    @Test func cloneLeavesTheSuspensionBehind() async throws {
        let source = configuration()
        let bundle = try await store.create(source, rootDiskFrom: baseImage, seed: seed)
        try suspend(bundle)

        let clone = try await store.clone(configuration(name: "copy"), from: source.id, files: nil, seed: nil)

        #expect(!FileManager.default.fileExists(atPath: clone.suspension.url.path))
        #expect(try await store.suspension(of: source.id) == Self.suspension)
    }

    @Test func stagesASnapshotFromASuspensionByCloningItsFiles() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try suspend(bundle)
        let record = SnapshotRecord(name: "saved", includesMemory: true, hardware: .test, networkPath: .direct)

        try await store.stageSnapshot(record.id, of: configuration.id, withSuspendedMemory: true)
        try await store.commitSnapshot(record, screen: nil, of: configuration.id)

        let saved = bundle.snapshot(record.id).savedState
        #expect(try Data(contentsOf: saved.memory) == Data(repeating: 7, count: 4096))
        #expect(try Data(contentsOf: saved.machineState) == Data("state".utf8))
        #expect(try await store.suspension(of: configuration.id) == Self.suspension, "the machine stays suspended")
        let mode = try FileManager.default.attributesOfItem(atPath: saved.memory.path)[.posixPermissions]
        #expect((mode as? NSNumber)?.intValue == 0o600, "the guest's memory stays the user's")
    }

    @Test func refusesASnapshotWithMemoryOfAMachineThatIsNotSuspended() async throws {
        let configuration = configuration()
        _ = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)

        await #expect(throws: (any Error).self) {
            try await store.stageSnapshot(UUID(), of: configuration.id, withSuspendedMemory: true)
        }
    }
}
