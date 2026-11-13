import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesStorage
import Testing

// What an earlier osmatesd or its workers left, born before this osmatesd started, goes to the trash at its start; the
// rest stays (ADR-0124 point 8).
extension FileMachineStoreTests {
    func folder(_ url: URL, holding bytes: Int = 4096) throws -> URL {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data(repeating: 9, count: bytes).write(to: url.appending(path: "data"))
        return url
    }

    // A start after the leftovers were made, as a successor's.
    func startedAfter() async throws -> Date {
        try await Task.sleep(for: .milliseconds(20))
        return .now
    }

    @Test func reclaimsACloneCutBeforeItJoined() async throws {
        let cut = try folder(store.stagingBundle(for: VirtualMachineID()).url)

        await store.reclaim(leftBefore: try await startedAfter())

        #expect(!exists(cut))
        #expect(await trashIsEmpty())
    }

    @Test func reclaimsStagedSnapshotsLeftBehind() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let kept = try await snapshot("kept", of: configuration)
        let staged = try folder(bundle.stagedSnapshot(UUID()).url)
        let creation = creation()
        try await store.beginCreation(creation)
        let inCreation = try folder(store.stagingBundle(for: creation.id).stagedSnapshot(UUID()).url)

        await store.reclaim(leftBefore: try await startedAfter())

        #expect(!exists(staged) && !exists(inCreation))
        #expect(try await store.snapshots(of: configuration.id) == [kept])
    }

    @Test func reclaimsAHalfSavedSuspension() async throws {
        let bundle = try await store.create(configuration(), rootDiskFrom: baseImage, seed: seed)
        let saving = try folder(bundle.suspension.staged.url, holding: 1 << 20)
        try Data().write(to: bundle.workerLock)

        await store.reclaim(leftBefore: try await startedAfter())

        #expect(!exists(saving))
    }

    @Test func keepsAHalfSavedSuspensionAWorkerHolds() async throws {
        let bundle = try await store.create(configuration(), rootDiskFrom: baseImage, seed: seed)
        let saving = try folder(bundle.suspension.staged.url)
        let worker = try LockHolder(bundle.workerLock)
        defer { worker.stop() }

        await store.reclaim(leftBefore: try await startedAfter())

        #expect(exists(saving))
    }

    // ADR-0152: Virtualization.framework's clones of discs that a worker left, unless a worker holds the bundle.
    @Test func movesALeftoverDiscsFolderToTheTrash() async throws {
        let bundle = try await store.create(configuration(), rootDiskFrom: baseImage, seed: seed)
        let discs = try folder(bundle.discs)

        let worker = try LockHolder(bundle.workerLock)
        await store.reclaim(leftBefore: try await startedAfter())
        #expect(exists(discs), "a running machine's")
        worker.stop()

        await store.reclaim(leftBefore: try await startedAfter())
        #expect(!exists(discs))
    }

    @Test func aCloneAndASnapshotCopyNoDiscs() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        _ = try folder(bundle.discs)
        let snapshot = try await snapshot("with discs", of: configuration)
        #expect(!exists(store.bundle(for: configuration.id).snapshot(snapshot.id).url.appending(path: "discs")))
        var copy = configuration
        copy.id = VirtualMachineID()
        copy.name = "copy"
        let clone = try await store.clone(
            copy, from: configuration.id, files: nil, seed: .cloudInit(seed), outOfBackups: false)
        #expect(!exists(clone.discs))
    }

    // A creation cut by a restart waits, interrupted, for Resume or Delete (ADR-0063).
    @Test func keepsACreationsStagingBundle() async throws {
        let creation = creation()
        try await store.beginCreation(creation)

        await store.reclaim(leftBefore: try await startedAfter())

        #expect(try await store.creations() == [creation])
    }

    @Test func leavesWhatOSMatesDidNotName() async throws {
        let bundle = try await store.create(configuration(), rootDiskFrom: baseImage, seed: seed)
        let notes = try folder(library.appending(path: "notes", directoryHint: .isDirectory))
        let foo = try folder(library.appending(path: ".foo.creating", directoryHint: .isDirectory))
        let lowercase = try folder(
            library.appending(path: ".\(UUID().uuidString.lowercased()).creating", directoryHint: .isDirectory))
        let notSnapshot = try folder(bundle.snapshots.appending(path: ".not-a-uuid.creating"))

        await store.reclaim(leftBefore: try await startedAfter())

        #expect(exists(notes) && exists(foo) && exists(lowercase) && exists(notSnapshot))
    }

    @Test func leavesWhatThisOsmatesdStaged() async throws {
        let startedAt = Date.now
        try await Task.sleep(for: .milliseconds(20))
        let bundle = try await store.create(configuration(), rootDiskFrom: baseImage, seed: seed)
        let clone = try folder(store.stagingBundle(for: VirtualMachineID()).url)
        let staged = try folder(bundle.stagedSnapshot(UUID()).url)
        let saving = try folder(bundle.suspension.staged.url)
        let copies = [".disk.img.incoming", ".disk.img.compacting", ".disk.img.growing"].map {
            bundle.url.appending(path: $0)
        }
        for copy in copies {
            try Data(repeating: 3, count: 8192).write(to: copy)
        }

        await store.reclaim(leftBefore: startedAt)

        #expect(exists(clone) && exists(staged) && exists(saving))
        #expect(copies.allSatisfy(exists), "a revert's, a compaction's and a growth's copy under way")
    }
}
