import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesStorage

// Deletes and reverts through the trash, leftovers taken up at start, and compaction (ADR-0053).
extension FileMachineStoreTests {
    func trashIsEmpty() async -> Bool {
        await store.trash.settle()
        return ((try? FileManager.default.contentsOfDirectory(atPath: store.trash.folder.path)) ?? []).isEmpty
    }

    func snapshot(_ name: String, of id: VirtualMachineID, in store: FileMachineStore? = nil) async throws
        -> SnapshotRecord
    {
        let store = store ?? self.store
        let record = SnapshotRecord(name: name, includesMemory: false, hardware: .test)
        try await store.stageSnapshot(record.id, of: id, withSuspendedMemory: false)
        try await store.commitSnapshot(record, screen: nil, of: id)
        return record
    }

    func write(_ text: String, at offset: UInt64 = 0, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        try handle.write(contentsOf: Data(text.utf8))
        try handle.synchronize()
    }

    func read(_ count: Int, at offset: UInt64 = 0, from url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        return String(decoding: try handle.read(upToCount: count) ?? Data(), as: UTF8.self)
    }

    // A store whose trash removes nothing until the test opens the gate.
    func gatedStore() -> (FileMachineStore, LibraryTrashTests.Gate) {
        let gate = LibraryTrashTests.Gate()
        let store = FileMachineStore(
            library: library, sshConfiguration: root.appending(path: "SSH/config"), removeTrashed: gate.remove)
        return (store, gate)
    }

    func trashed(by store: FileMachineStore) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: store.trash.folder, includingPropertiesForKeys: nil)) ?? []
    }

    @Test func deletesThroughTheTrash() async throws {
        let (store, gate) = gatedStore()
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try write("WRITTEN", to: bundle.rootDisk)

        try await store.delete(configuration.id)

        #expect(!FileManager.default.fileExists(atPath: bundle.url.path))
        #expect(try await store.machines().isEmpty)
        let waiting = try #require(trashed(by: store).first)
        #expect(try read(7, from: waiting.appending(path: "disk.img")) == "WRITTEN")
        gate.open()
        await store.trash.settle()
        #expect(trashed(by: store).isEmpty)
    }

    @Test func deletesSnapshotsThroughTheTrash() async throws {
        let (store, gate) = gatedStore()
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let record = try await snapshot("clean", of: configuration.id, in: store)
        try write("CHANGED", to: bundle.snapshot(record.id).rootDisk)

        try await store.deleteSnapshot(record.id, of: configuration.id)

        #expect(!FileManager.default.fileExists(atPath: bundle.snapshot(record.id).url.path))
        let waiting = try #require(trashed(by: store).first)
        #expect(try read(7, from: waiting.appending(path: "disk.img")) == "CHANGED")
        gate.open()
        await store.trash.settle()
        #expect(trashed(by: store).isEmpty)
        #expect(try read(4, from: bundle.rootDisk) == "BOOT")
    }

    @Test func revertSwapsAndTrashesTheReplacedDisk() async throws {
        let (store, gate) = gatedStore()
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try write("BEFORE", at: 4096, to: bundle.rootDisk)
        let record = try await snapshot("before", of: configuration.id, in: store)
        try write("AFTER!", at: 4096, to: bundle.rootDisk)

        try await store.revert(configuration.id, to: record.id)

        #expect(try read(6, at: 4096, from: bundle.rootDisk) == "BEFORE")
        #expect(try read(6, at: 4096, from: bundle.snapshot(record.id).rootDisk) == "BEFORE")
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: bundle.url.path).filter { $0.hasPrefix(".") }.isEmpty)
        let replaced = try #require(trashed(by: store).first)
        #expect(try read(6, at: 4096, from: replaced) == "AFTER!", "the old disk waits in the trash")
        #expect(try DiskImageFile.fullClones(of: bundle.rootDisk) == 2, "it shares its data until its machine starts")
        gate.open()
        await store.trash.settle()
        #expect(trashed(by: store).isEmpty)
    }

    // The answer file holds the account's password; it never waits in the trash.
    @Test func removesSmallFilesAtOnce() async throws {
        let (store, gate) = gatedStore()
        let configuration = configuration()
        _ = try await store.stage(configuration)
        let staging = store.stagingBundle(for: configuration.id)
        try Data("password".utf8).write(to: staging.answerFile)
        try Data("record".utf8).write(to: staging.creationRecord)
        try Data(repeating: 1, count: 8192).write(to: staging.installationMedia)

        try await store.commitStaged(configuration.id)

        let bundle = store.bundle(for: configuration.id)
        for file in [bundle.answerFile, bundle.creationRecord, bundle.installationMedia] {
            #expect(!FileManager.default.fileExists(atPath: file.path), "\(file.lastPathComponent)")
        }
        #expect(trashed(by: store).count == 1, "only the installation media waits")
        gate.open()
        await store.trash.settle()
    }

    @Test func ignoresTheTrashWhenListingMachinesAndCreations() async throws {
        let kept = try await store.create(configuration(name: "kept"), rootDiskFrom: baseImage, seed: seed)
        let gone = configuration(name: "gone")
        _ = try await store.create(gone, rootDiskFrom: baseImage, seed: seed)
        try await store.delete(gone.id)
        // As an earlier osmatesd could leave it: a bundle and a staging bundle in the trash.
        try FileManager.default.copyItem(
            at: kept.url,
            to: store.trash.folder.appending(path: kept.url.lastPathComponent, directoryHint: .isDirectory))
        try FileManager.default.createDirectory(
            at: store.trash.folder.appending(path: ".\(VirtualMachineID()).creating"), withIntermediateDirectories: true
        )

        #expect(try await store.machines().map(\.name) == ["kept"])
        #expect(try await store.creations().isEmpty)
    }

    @Test func reclaimsLeftoversAtStart() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        for leftover in [".disk.img.incoming", ".nvram.bin.incoming", ".disk.img.compacting"] {
            try Data(repeating: 3, count: 8192).write(to: bundle.url.appending(path: leftover))
        }
        let earlier = store.trash.folder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: earlier, withIntermediateDirectories: true)
        try Data(repeating: 4, count: 8192).write(to: earlier.appending(path: "disk.img"))

        let gate = LibraryTrashTests.Gate()
        let restarted = FileMachineStore(
            library: library, sshConfiguration: root.appending(path: "SSH/config"), removeTrashed: gate.remove)
        await restarted.reclaim(leftBefore: try await startedAfter())
        gate.open()
        await restarted.trash.settle()

        #expect(gate.attempts == 4, "the three copies and the earlier item, each once")

        #expect(
            try FileManager.default.contentsOfDirectory(atPath: bundle.url.path).filter { $0.hasPrefix(".") }.isEmpty)
        #expect(await trashIsEmpty())
        #expect(try read(4, from: bundle.rootDisk) == "BOOT")
    }

    @Test func waitsForTheTrashToSettle() async throws {
        let (store, gate) = gatedStore()
        let configuration = configuration()
        _ = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        #expect(await !store.settleDeletes(within: .seconds(1)), "nothing to wait for")
        try await store.delete(configuration.id)

        #expect(await store.settleDeletes(within: .milliseconds(100)), "still removing after the limit")
        gate.open()
        #expect(await store.settleDeletes(within: .seconds(10)))
        #expect(!store.trash.isRemoving)
    }

    // The bundle's other files, its snapshots and its clones are as they were; the disk reads the same.
    @Test func compactsADiskAndKeepsItsIdentity() async throws {
        let store = FileMachineStore(
            library: library, sshConfiguration: root.appending(path: "SSH/config"),
            volume: { _ in
                LibraryVolume(name: "Macintosh HD", available: 1 << 40, free: 1 << 40)
            })
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try Data("identifier".utf8).write(to: bundle.machineIdentifier)
        try Data("variables".utf8).write(to: bundle.variableStore)
        try FileManager.default.createDirectory(at: bundle.tpmState, withIntermediateDirectories: true)
        try Data("sealed".utf8).write(to: bundle.tpmState.appending(path: "permanent"))
        try write("BLOCKS", at: 5 << 30, to: bundle.rootDisk)
        let record = try await snapshot("before", of: configuration.id, in: store)
        try write("LATER!", at: 3 << 30, to: bundle.rootDisk)
        let kept =
            [bundle.configuration, bundle.machineIdentifier, bundle.variableStore, bundle.seed]
            + [bundle.tpmState.appending(path: "permanent"), bundle.snapshot(record.id).manifest]
        let before = try kept.map { try Data(contentsOf: $0) }
        let progress = Progresses()
        let layout = try await store.layout(of: configuration.id)

        let written = try await store.compactDisk(of: configuration.id) { progress.add($0) }

        #expect(try kept.map { try Data(contentsOf: $0) } == before)
        #expect(try read(4, from: bundle.rootDisk) == "BOOT")
        #expect(try read(6, at: 3 << 30, from: bundle.rootDisk) == "LATER!")
        #expect(try read(6, at: 5 << 30, from: bundle.rootDisk) == "BLOCKS")
        #expect(try read(6, at: 3 << 30, from: bundle.snapshot(record.id).rootDisk) == "\0\0\0\0\0\0")
        #expect(try FileManager.default.attributesOfItem(atPath: bundle.rootDisk.path)[.size] as? UInt64 == 8 << 30)
        #expect(written == 3 << 20, "three units hold data")
        #expect(layout.compactedSize == 3 << 20 && layout.extents >= 1)
        #expect(try await store.layout(of: configuration.id).compactedSize == 3 << 20)
        #expect(progress.values.last == written)
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: bundle.url.path).filter { $0.hasPrefix(".") }.isEmpty)
        await store.trash.settle()
    }

    @Test func cancelsACompactionAndRemovesThePartFile() async throws {
        let store = FileMachineStore(
            library: library, sshConfiguration: root.appending(path: "SSH/config"),
            volume: { _ in
                LibraryVolume(name: "Macintosh HD", available: 1 << 40, free: 1 << 40)
            })
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try write("WRITTEN", at: 2 << 30, to: bundle.rootDisk)

        let compaction = Task { try await store.compactDisk(of: configuration.id) { _ in } }
        compaction.cancel()

        await #expect(throws: CancellationError.self) { try await compaction.value }
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: bundle.url.path).filter { $0.hasPrefix(".") }.isEmpty)
        #expect(try read(4, from: bundle.rootDisk) == "BOOT")
        #expect(try read(7, at: 2 << 30, from: bundle.rootDisk) == "WRITTEN")
        #expect(await trashIsEmpty())
    }

    @Test func reportsWhatTheDiskTakes() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)

        let usage = try #require(await store.diskUsage(of: configuration.id))

        #expect(usage.size == 8 << 30)
        #expect(usage.allocated >= 4096 && usage.allocated < 8 << 30)
        #expect(usage.layout == nil, "counted only on request")
        #expect(try await DiskImageFile.layout(of: bundle.rootDisk) == store.layout(of: configuration.id))
        let missing = VirtualMachineID()
        #expect(await store.diskUsage(of: missing) == nil)
        await #expect(throws: StorageError.noBundle(missing)) { try await store.layout(of: missing) }

        // What a guest's TRIM gives back shows at once (ADR-0075).
        let handle = try FileHandle(forWritingTo: bundle.rootDisk)
        defer { try? handle.close() }
        try handle.seek(toOffset: 1 << 30)
        try handle.write(contentsOf: Data(repeating: 0x5A, count: 4 << 20))
        try handle.synchronize()
        let written = try #require(await store.diskUsage(of: configuration.id)).allocated
        #expect(written >= usage.allocated + (4 << 20))
        var hole = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: 1 << 30, fp_length: 1 << 20)
        #expect(fcntl(handle.fileDescriptor, F_PUNCHHOLE, &hole) == 0)
        #expect(try #require(await store.diskUsage(of: configuration.id)).allocated == written - (1 << 20))
    }
}

// The bytes a compaction reported copied, from its queue.
final class Progresses: Sendable {
    private let recorded = Mutex<[UInt64]>([])

    func add(_ value: UInt64) {
        recorded.withLock { $0.append(value) }
    }

    var values: [UInt64] { recorded.withLock { $0 } }
}
