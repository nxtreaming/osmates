import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesStorage
import Testing

// A snapshot keeps the screen, its manifest is rewritten whole, and a listing says what deleting it frees (ADR-0079).
extension FileMachineStoreTests {
    static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    func snapshot(
        _ name: String, of configuration: MachineConfiguration, screen: Data? = nil, createdAt: Date = .now
    ) async throws -> SnapshotRecord {
        let record = SnapshotRecord(name: name, createdAt: createdAt, includesMemory: false, hardware: .test)
        try await store.stageSnapshot(record.id, of: configuration.id, withSuspendedMemory: false)
        try await store.commitSnapshot(record, screen: screen, of: configuration.id)
        return record
    }

    @Test func writesTheScreenIntoTheSnapshot() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)

        let record = try await snapshot("warm", of: configuration, screen: Self.png)

        #expect(try Data(contentsOf: bundle.snapshot(record.id).screen) == Self.png)
        #expect(try await store.snapshotScreen(record.id, of: configuration.id) == Self.png)
        #expect(await store.details(of: record, of: configuration.id, includingReclaimableBytes: false).hasScreen)
    }

    @Test func clonesTheLastScreenOfAStoppedMachine() async throws {
        let configuration = configuration()
        _ = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try await store.saveThumbnail(Self.png, for: configuration.id)

        let record = try await snapshot("cold", of: configuration)
        try await store.saveThumbnail(Data("newer".utf8), for: configuration.id)

        #expect(try await store.snapshotScreen(record.id, of: configuration.id) == Self.png)
    }

    @Test func aSnapshotWithoutAScreenHasNone() async throws {
        let configuration = configuration()
        _ = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)

        let record = try await snapshot("blank", of: configuration)

        #expect(try await store.snapshotScreen(record.id, of: configuration.id) == nil)
        #expect(await !store.details(of: record, of: configuration.id, includingReclaimableBytes: false).hasScreen)
    }

    @Test func rewritesAManifestAtomically() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        var record = try await snapshot("clean", of: configuration)
        let disk = try FileManager.default.attributesOfItem(atPath: bundle.snapshot(record.id).rootDisk.path)

        record.name = "renamed"
        record.isKept = true
        try await store.updateSnapshot(record, of: configuration.id)

        #expect(try await store.snapshots(of: configuration.id) == [record])
        let after = try FileManager.default.attributesOfItem(atPath: bundle.snapshot(record.id).rootDisk.path)
        #expect(after[.systemFileNumber] as? Int == disk[.systemFileNumber] as? Int, "the disk stays")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: bundle.snapshot(record.id).url.path)
        #expect(!leftovers.contains { $0.hasPrefix(".") }, "no temporary file")
        await #expect(throws: StorageError.self) {
            try await store.updateSnapshot(
                SnapshotRecord(name: "gone", includesMemory: false, hardware: .test), of: configuration.id)
        }
    }

    // APFS shares a clone's blocks until one side writes: the snapshot then holds the 1 MiB the machine overwrote.
    // The written range is past the base image's, whose blocks the disk shares with it too.
    @Test func reclaimableSizeCountsOnlyUnsharedBlocks() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let disk = try FileHandle(forWritingTo: bundle.rootDisk)
        defer { try? disk.close() }
        try disk.seek(toOffset: 4 << 20)
        try disk.write(contentsOf: Data(repeating: 0x5A, count: 1 << 20))
        try disk.synchronize()
        let record = try await snapshot("shared", of: configuration)
        let shared = try #require(
            await store.details(of: record, of: configuration.id, includingReclaimableBytes: true).reclaimableBytes)

        try disk.seek(toOffset: 4 << 20)
        try disk.write(contentsOf: Data(repeating: 0xA5, count: 1 << 20))
        try disk.synchronize()
        let snapshotDisk = try FileHandle(forReadingFrom: bundle.snapshot(record.id).rootDisk)
        try snapshotDisk.synchronize()
        try snapshotDisk.close()

        let unshared = try #require(
            await store.details(of: record, of: configuration.id, includingReclaimableBytes: true).reclaimableBytes)
        #expect(shared < 256 << 10, "only its small files")
        #expect(unshared - shared >= 1 << 20 && unshared - shared < (1 << 20) + (256 << 10))
    }

    @Test func readsWhatDeletingFreesOnlyWhenAsked() async throws {
        let configuration = configuration()
        _ = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let record = try await snapshot("warm", of: configuration, screen: Self.png)

        let listed = await store.details(of: record, of: configuration.id, includingReclaimableBytes: false)
        let sized = await store.details(of: record, of: configuration.id, includingReclaimableBytes: true)

        #expect(listed.reclaimableBytes == nil && listed.hasScreen)
        #expect(sized.reclaimableBytes != nil && sized.hasScreen)
    }

    @Test func listsDetailsNewestLast() async throws {
        let configuration = configuration()
        _ = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let first = try await snapshot("first", of: configuration, createdAt: .now.addingTimeInterval(-60))
        let second = try await snapshot("second", of: configuration)

        let records = try await store.snapshots(of: configuration.id)
        var details: [SnapshotDetails] = []
        for record in records {
            details.append(await store.details(of: record, of: configuration.id, includingReclaimableBytes: false))
        }
        #expect(details.map(\.id) == [first.id, second.id])
    }
}
