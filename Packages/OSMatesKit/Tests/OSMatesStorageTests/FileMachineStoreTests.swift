import Foundation
import OSMatesDomain
import OSMatesStorage
import Testing

@Suite struct FileMachineStoreTests {
    let library: URL
    let baseImage: URL
    let store: FileMachineStore
    let seed = CloudInitSeed(
        instanceID: "instance-1", hostname: "dev", user: "dat", macAddress: MACAddress("02:05:a7:de:00:01")!)

    init() throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-storage-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        library = root.appending(path: "Machines", directoryHint: .isDirectory)
        baseImage = root.appending(path: "base.img")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var bytes = Data(repeating: 0, count: 1 << 20)
        bytes.replaceSubrange(0..<4, with: Data("BOOT".utf8))
        bytes.replaceSubrange(bytes.count - 4..<bytes.count, with: Data("TAIL".utf8))
        try bytes.write(to: baseImage)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: baseImage.path)
        store = FileMachineStore(library: library)
    }

    func configuration(name: String = "dev") -> MachineConfiguration {
        MachineConfiguration(
            name: name, cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
            network: .nat(macAddress: seed.macAddress), account: GuestAccount(user: "dat"))
    }

    @Test func createsACompleteBundle() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)

        #expect(bundle == store.bundle(for: configuration.id))
        #expect(try MachineConfiguration.decode(Data(contentsOf: bundle.configuration)) == configuration)
        let disk = try FileHandle(forReadingFrom: bundle.rootDisk)
        defer { try? disk.close() }
        #expect(try disk.read(upToCount: 4) == Data("BOOT".utf8))
        try disk.seek(toOffset: (1 << 20) - 4)
        #expect(try disk.read(upToCount: 4) == Data("TAIL".utf8))
        let attributes = try FileManager.default.attributesOfItem(atPath: bundle.rootDisk.path)
        #expect(attributes[.size] as? UInt64 == 8 << 30)
        #expect(attributes[.posixPermissions] as? Int == 0o644)
        try expectSeed(at: bundle.seed)
        #expect(try FileManager.default.contentsOfDirectory(atPath: library.path) == [bundle.url.lastPathComponent])
    }

    @Test func listsMachinesByNameAndSkipsUnreadableBundles() async throws {
        let web = try await store.create(configuration(name: "web"), rootDiskFrom: baseImage, seed: seed)
        let api = try await store.create(configuration(name: "api"), rootDiskFrom: baseImage, seed: seed)
        let broken = library.appending(path: "\(VirtualMachineID()).osmate", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: broken.appending(path: "config.json"))

        let machines = try await store.machines()
        #expect(machines.map(\.name) == ["api", "web"])
        #expect(Set(machines.map { store.bundle(for: $0.id) }) == [web, api])
    }

    @Test func refusesToCreateAMachineTwice() async throws {
        let configuration = configuration()
        _ = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        await #expect(throws: StorageError.self) {
            try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        }
    }

    @Test func leavesNothingBehindWhenCreationFails() async throws {
        await #expect(throws: StorageError.self) {
            try await store.create(
                configuration(), rootDiskFrom: baseImage.deletingLastPathComponent().appending(path: "missing.img"),
                seed: seed)
        }
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: library.path)) ?? []
        #expect(leftovers.isEmpty)
    }

    @Test func refusesADiskSmallerThanItsImage() async throws {
        var tiny = configuration()
        tiny.diskSize = 512 * 1024
        await #expect(throws: StorageError.diskTooSmall(requested: 512 * 1024, image: 1 << 20)) {
            try await store.create(tiny, rootDiskFrom: baseImage, seed: seed)
        }
    }

    @Test func deletesABundle() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try await store.delete(configuration.id)
        #expect(!FileManager.default.fileExists(atPath: bundle.url.path))
        await #expect(throws: StorageError.noBundle(configuration.id)) { try await store.delete(configuration.id) }
    }

    @Test func putsTheGuestAgentOnTheSeedVolume() async throws {
        let agent = baseImage.deletingLastPathComponent().appending(path: "osmates-agent-linux-arm64")
        let executable = Data("\u{7F}ELF a recognisable executable".utf8)
        try executable.write(to: agent)
        let store = FileMachineStore(library: library, guestAgent: agent)

        let bundle = try await store.create(configuration(), rootDiskFrom: baseImage, seed: seed)

        try expectSeed(at: bundle.seed)
        let iso = try Data(contentsOf: bundle.seed)
        #expect(iso.range(of: executable) != nil)
        #expect(iso.range(of: Data(CloudInitSeed.agentFileName.uppercased().utf8)) != nil)
    }

    @Test func writesTheSeedAgainWithTheCurrentAgent() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let agent = baseImage.deletingLastPathComponent().appending(path: "osmates-agent-new")
        let executable = Data("\u{7F}ELF a newer build".utf8)
        try executable.write(to: agent)

        try await FileMachineStore(library: library, guestAgent: agent).writeSeed(seed, for: configuration.id)

        try expectSeed(at: bundle.seed)
        #expect(try Data(contentsOf: bundle.seed).range(of: executable) != nil)
        let missing = VirtualMachineID()
        await #expect(throws: StorageError.noBundle(missing)) { try await store.writeSeed(seed, for: missing) }
    }

    func expectSeed(at url: URL) throws {
        let iso = try Data(contentsOf: url)
        // ISO 9660: the primary volume descriptor is at sector 16, its volume identifier at byte 40.
        let descriptor = iso[(16 * 2048)..<(17 * 2048)]
        #expect(descriptor.prefix(6).dropFirst() == Data("CD001".utf8))
        let label = String(decoding: descriptor.dropFirst(40).prefix(32), as: UTF8.self)
        #expect(label.trimmingCharacters(in: .whitespaces.union(["\0"])).lowercased() == "cidata")
        for (_, text) in seed.files {
            #expect(iso.range(of: Data(text.utf8)) != nil)
        }
    }
}

extension FileMachineStoreTests {
    @Test func snapshotsAStoppedMachineAndRevertsToIt() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try Data("nvram before".utf8).write(to: bundle.variableStore)
        let record = SnapshotRecord(name: "clean", includesMemory: false)

        try await store.stageSnapshot(record.id, of: configuration.id)
        try await store.commitSnapshot(record, of: configuration.id)
        #expect(try await store.snapshots(of: configuration.id) == [record])
        let files = bundle.snapshot(record.id)
        #expect(FileManager.default.fileExists(atPath: files.rootDisk.path))
        #expect(try Data(contentsOf: files.variableStore) == Data("nvram before".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: bundle.snapshots.path) == [record.id.uuidString])

        let disk = try FileHandle(forWritingTo: bundle.rootDisk)
        try disk.write(contentsOf: Data("CHANGED".utf8))
        try disk.close()
        try Data("nvram after".utf8).write(to: bundle.variableStore)
        try await store.revert(configuration.id, to: record.id)

        let reverted = try FileHandle(forReadingFrom: bundle.rootDisk)
        defer { try? reverted.close() }
        #expect(try reverted.read(upToCount: 4) == Data("BOOT".utf8))
        #expect(try Data(contentsOf: bundle.variableStore) == Data("nvram before".utf8))
        #expect(try FileManager.default.attributesOfItem(atPath: bundle.rootDisk.path)[.size] as? UInt64 == 8 << 30)
    }

    @Test func deletesSnapshotsAndDiscardsStagedOnes() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let kept = SnapshotRecord(name: "kept", includesMemory: false)
        try await store.stageSnapshot(kept.id, of: configuration.id)
        try await store.commitSnapshot(kept, of: configuration.id)
        let abandoned = SnapshotRecord(name: "abandoned", includesMemory: false)
        try await store.stageSnapshot(abandoned.id, of: configuration.id)
        await store.discardStagedSnapshot(abandoned.id, of: configuration.id)

        try await store.deleteSnapshot(kept.id, of: configuration.id)
        #expect(try await store.snapshots(of: configuration.id).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: bundle.snapshots.path).isEmpty)
        await #expect(throws: StorageError.noSnapshot(kept.id)) {
            try await store.deleteSnapshot(kept.id, of: configuration.id)
        }
    }
}
