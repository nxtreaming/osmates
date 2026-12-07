import CryptoKit
import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesStorage

// Libraries on other volumes through bookmarks, offline machines, moves and copies a person made (ADR-0159). The
// volumes are folders a fake mounts and unplugs.
@Suite(.timeLimit(.minutes(1))) final class FileMachineStoreVolumeTests {
    static let external = "7A1B2C3D-0000-4000-8000-0000000000E7"

    let root: URL
    let startup: URL
    let library: URL
    let drive: URL
    let volumes: FakeHostVolumes
    let store: FileMachineStore

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-volume-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        startup = root.appending(path: "Startup", directoryHint: .isDirectory)
        library = startup.appending(path: "Machines", directoryHint: .isDirectory)
        drive = root.appending(path: "Samsung T7", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        volumes = FakeHostVolumes(startup: startup)
        volumes.add(
            HostVolume(url: drive, id: Self.external, name: "Samsung T7", isInternal: false, isEjectable: true))
        store = FileMachineStore(
            library: library, sshConfiguration: root.appending(path: "SSH/config"), volumes: volumes)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    var driveLibrary: URL {
        drive.appending(path: MachineVolume.libraryFolderName, directoryHint: .isDirectory)
    }

    func configuration(name: String = "dev") -> MachineConfiguration {
        MachineConfiguration(
            name: name, cpuCount: 2, memorySize: 2 << 30, diskSize: 64 << 20,
            network: .nat(macAddress: MACAddress("02:05:a7:de:00:01")!), account: GuestAccount(user: "me"))
    }

    // A stopped machine's bundle: a sparse disk with data at its start, middle and end, its variables, and a snapshot.
    @discardableResult
    func place(_ machine: MachineConfiguration, in folder: URL? = nil, middle: Int = 1 << 20) throws -> MachineBundle {
        let bundle = MachineBundle(library: folder ?? library, id: machine.id)
        try FileManager.default.createDirectory(
            at: bundle.url.appending(path: "snapshots/one", directoryHint: .isDirectory),
            withIntermediateDirectories: true)
        try machine.encoded().write(to: bundle.configuration)
        try Data("variables".utf8).write(to: bundle.variableStore)
        let disk = open(bundle.rootDisk.path, O_RDWR | O_CREAT | O_TRUNC, 0o644)
        #expect(disk >= 0)
        defer { close(disk) }
        #expect(ftruncate(disk, off_t(machine.diskSize)) == 0)
        for (offset, length) in [(0, 4096), (32 << 20, middle), (Int(machine.diskSize) - 4096, 4096)] {
            let bytes = (0..<length).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ offset) }
            #expect(pwrite(disk, bytes, length, off_t(offset)) == length)
        }
        try Data("snapshot".utf8).write(to: bundle.url.appending(path: "snapshots/one/manifest.json"))
        return bundle
    }

    func digest(_ file: URL) throws -> SHA256.Digest {
        SHA256.hash(data: try Data(contentsOf: file))
    }

    func allocated(_ file: URL) -> UInt64 {
        var status = stat()
        return lstat(file.path, &status) == 0 ? UInt64(status.st_blocks) * 512 : 0
    }

    func names(in folder: URL) async -> [String] {
        await store.trash.settle()
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0 != LibraryTrash.folderName && $0 != ".volumes.json" }.sorted()
    }

    func move(_ id: VirtualMachineID, to volume: String = external) async throws -> [MoveProgress] {
        let reports = Reports()
        try await store.move(id, to: volume) { reports.append($0) }
        return reports.all
    }

    final class Reports: Sendable {
        private let reports = Mutex<[MoveProgress]>([])
        func append(_ report: MoveProgress) { reports.withLock { $0.append(report) } }
        var all: [MoveProgress] { reports.withLock { $0 } }
    }

    @Test func movesAMachineOntoAnotherVolumeAndReadsItBack() async throws {
        let machine = configuration()
        let original = try place(machine)
        let disk = try digest(original.rootDisk)
        try FileMachineStore.setExcludedFromBackup(true, original.url)

        let reports = try await move(machine.id)

        let moved = MachineBundle(library: driveLibrary, id: machine.id)
        #expect(store.bundle(for: machine.id) == moved)
        #expect(try digest(moved.rootDisk) == disk)
        #expect(try Data(contentsOf: moved.variableStore) == Data("variables".utf8))
        #expect(FileManager.default.fileExists(atPath: moved.url.appending(path: "snapshots/one/manifest.json").path))
        #expect(allocated(moved.rootDisk) < 8 << 20, "the copy keeps the disk's holes")
        #expect(try moved.url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        let last = try #require(reports.last)
        #expect(last.copied == last.total && last.checked == last.total && last.total >= 1 << 20)
        #expect(await names(in: library) == [], "the original goes once the copy is whole")
        #expect(try await store.machines().map(\.id) == [machine.id])
        #expect(await store.volume(of: machine.id)?.id == Self.external)
    }

    // Linux from an ISO's copy of an ISO moves with its bundle, and drive 1 names it there (ADR-0204).
    @Test func aMovedMachinesDriveHoldsItsMovedCopyOfAnISO() async throws {
        var machine = configuration()
        let original = MachineBundle(library: library, id: machine.id)
        machine.disc = original.copiedDisc(named: "ubuntu.iso")
        try place(machine)
        try FileManager.default.createDirectory(at: original.copiedDiscs, withIntermediateDirectories: true)
        try Data("ISO".utf8).write(to: original.copiedDisc(named: "ubuntu.iso"))

        _ = try await move(machine.id)

        let moved = MachineBundle(library: driveLibrary, id: machine.id)
        #expect(try Data(contentsOf: moved.copiedDisc(named: "ubuntu.iso")) == Data("ISO".utf8))
        let recorded = try MachineConfiguration.decode(Data(contentsOf: moved.configuration))
        #expect(recorded.disc == moved.copiedDisc(named: "ubuntu.iso"))
        #expect(try await store.machines().first?.disc == moved.copiedDisc(named: "ubuntu.iso"))
    }

    @Test func aMachineWhoseVolumeGoesIsOfflineAndNothingOfItIsMadeAgain() async throws {
        let machine = configuration()
        try place(machine)
        _ = try await move(machine.id)
        let before = try FileManager.default.contentsOfDirectory(atPath: driveLibrary.path).sorted()

        volumes.detach(Self.external)

        #expect(try await store.machines().isEmpty)
        let offline = await store.offlineMachines()
        #expect(offline.map(\.configuration.id) == [machine.id])
        #expect(offline.first?.volume == "Samsung T7")
        let volume = try #require(await store.volumes().first { $0.id == Self.external })
        #expect(!volume.isAttached && volume.refusal == .notAttached && volume.machines == 1)
        await #expect(throws: (any Error).self) { try await store.update(machine) }
        await #expect(throws: (any Error).self) { _ = try await store.sshKey(for: machine.id, name: "dev") }
        await #expect(throws: (any Error).self) {
            try await store.stageSnapshot(UUID(), of: machine.id, withSuspendedMemory: false)
        }
        await #expect(throws: (any Error).self) { try await store.libraryVolume(on: Self.external) }
        #expect(await names(in: library) == [], "never made again on the startup volume")
        #expect(!FileManager.default.fileExists(atPath: drive.path), "nor where the volume was mounted")

        volumes.attach(Self.external)

        #expect(try FileManager.default.contentsOfDirectory(atPath: driveLibrary.path).sorted() == before)
        #expect(try await store.machines().map(\.id) == [machine.id])
        #expect(await store.offlineMachines().isEmpty)
    }

    @Test func findsTheLibraryWhereverTheVolumeIsMounted() async throws {
        let machine = configuration()
        try place(machine)
        _ = try await move(machine.id)
        let elsewhere = root.appending(path: "Samsung T7 1", directoryHint: .isDirectory)

        volumes.remount(Self.external, at: elsewhere)

        #expect(try await store.machines().map(\.id) == [machine.id])
        #expect(store.bundle(for: machine.id).url.path.hasPrefix(elsewhere.path))
    }

    // Foundation's stale bookmark still finds the folder; the record takes a new one made from where it is now.
    @Test func makesAStaleBookmarkAgain() async throws {
        let machine = configuration()
        try place(machine)
        _ = try await move(machine.id)
        let elsewhere = root.appending(path: "Samsung T7 1", directoryHint: .isDirectory)
        volumes.remount(Self.external, at: elsewhere)
        let made = volumes.bookmarksMade

        _ = try await store.machines()

        #expect(volumes.bookmarksMade == made + 1)
        let record = try #require(store.folders.registry().libraries.first)
        #expect(volumes.resolve(record.bookmark)?.isStale == false)
        _ = try await store.machines()
        #expect(volumes.bookmarksMade == made + 1, "a fresh bookmark is kept")
    }

    // The next save would otherwise drop the record of every other library.
    @Test func keepsARegistryItCannotReadAside() async throws {
        let unreadable = Data("{ not json".utf8)
        try unreadable.write(to: store.folders.registryFile)
        let machine = configuration()
        try place(machine)

        _ = try await move(machine.id)

        #expect(try Data(contentsOf: store.folders.unreadableRegistryFile) == unreadable)
        #expect(store.folders.registry().libraries.map(\.volume) == [Self.external])
    }

    @Test func aVolumeOfTheSameNameIsNotTheLibrarysOwn() async throws {
        let machine = configuration()
        try place(machine)
        _ = try await move(machine.id)
        volumes.detach(Self.external)
        let impostor = root.appending(path: "Other T7", directoryHint: .isDirectory)
        volumes.add(HostVolume(url: impostor, id: "11111111-0000-4000-8000-000000000000", name: "Samsung T7"))
        try place(machine, in: impostor.appending(path: MachineVolume.libraryFolderName, directoryHint: .isDirectory))

        #expect(try await store.machines().isEmpty)
        #expect(await store.offlineMachines().map(\.configuration.id) == [machine.id])
    }

    // The variables, read after the configuration and the disk, cannot be read once the copy has begun.
    @Test func aFailureHalfwayLeavesTheMachineWhereItWas() async throws {
        let machine = configuration()
        let original = try place(machine)
        let disk = try digest(original.rootDisk)
        let variables = original.variableStore.path
        defer { chmod(variables, 0o644) }

        await #expect(throws: (any Error).self) {
            try await store.move(machine.id, to: Self.external) { _ in chmod(variables, 0) }
        }

        #expect(store.bundle(for: machine.id) == original)
        #expect(try digest(original.rootDisk) == disk)
        #expect(await names(in: driveLibrary) == [])
        #expect(try await store.machines().map(\.id) == [machine.id])
        #expect(await store.volume(of: machine.id)?.isStartup == true)
    }

    @Test func aCancelledMoveLeavesTheMachineWhereItWas() async throws {
        let machine = configuration()
        let original = try place(machine, middle: 24 << 20)
        let started = AsyncStream.makeStream(of: Void.self)
        // The copy waits at its first report until the cancel has reached it.
        let cancelled = DispatchSemaphore(value: 0)
        let first = Mutex(true)
        let move = Task { [store] in
            try await store.move(machine.id, to: Self.external) { _ in
                let isFirst = first.withLock { isFirst in
                    defer { isFirst = false }
                    return isFirst
                }
                guard isFirst else { return }
                started.continuation.yield()
                cancelled.wait()
            }
        }
        for await _ in started.stream { break }

        move.cancel()
        cancelled.signal()

        await #expect(throws: CancellationError.self) { try await move.value }
        #expect(store.bundle(for: machine.id) == original)
        #expect(await names(in: driveLibrary) == [])
        #expect(await names(in: library) == ["\(machine.id).osmate"])
    }

    @Test func refusesAVolumeThatIsNotAPFS() async throws {
        let machine = configuration()
        try place(machine)
        let stick = root.appending(path: "USB Stick", directoryHint: .isDirectory)
        volumes.add(
            HostVolume(url: stick, id: "22222222-0000-4000-8000-000000000000", name: "USB Stick", format: "exfat"))

        await #expect(throws: VolumeProblem.volume(.notAPFS, volume: "USB Stick", format: "exfat")) {
            _ = try await move(machine.id, to: "22222222-0000-4000-8000-000000000000")
        }
        #expect(await store.volumes().first { $0.name == "USB Stick" }?.refusal == .notAPFS)
        #expect(!FileManager.default.fileExists(atPath: stick.appending(path: MachineVolume.libraryFolderName).path))
    }

    @Test func aBundleFinderDuplicatedStaysOut() async throws {
        let machine = configuration()
        let original = try place(machine)
        let duplicate = library.appending(path: "\(machine.id) copy.osmate", directoryHint: .isDirectory)
        try FileManager.default.copyItem(at: original.url, to: duplicate)

        #expect(try await store.machines().map(\.id) == [machine.id])
        #expect(store.bundle(for: machine.id) == original)
        #expect(FileManager.default.fileExists(atPath: duplicate.path), "a copy is never touched")
    }

    @Test func aCopyOnAnotherVolumeStaysOutWhileTheMachineIsWhereItWas() async throws {
        let machine = configuration()
        let original = try place(machine)
        let other = configuration(name: "other")
        try place(other)
        _ = try await move(other.id)
        try FileManager.default.copyItem(
            at: original.url, to: MachineBundle(library: driveLibrary, id: machine.id).url)

        #expect(
            try await store.machines().map(\.id).sorted { $0.description < $1.description }
                == [machine.id, other.id].sorted { $0.description < $1.description })
        #expect(store.bundle(for: machine.id) == original)
    }

    @Test func aCopyDoesNotStandInForAnOfflineMachine() async throws {
        let machine = configuration()
        try place(machine)
        _ = try await move(machine.id)
        try place(machine)

        volumes.detach(Self.external)

        #expect(try await store.machines().isEmpty)
        #expect(await store.offlineMachines().map(\.configuration.id) == [machine.id])
    }

    @Test func aBundleMovedByHandIsTheMachineWhereItIs() async throws {
        let machine = configuration()
        try place(machine)
        _ = try await move(machine.id)
        try FileManager.default.moveItem(
            at: MachineBundle(library: driveLibrary, id: machine.id).url,
            to: MachineBundle(library: library, id: machine.id).url)

        #expect(try await store.machines().map(\.id) == [machine.id])
        #expect(store.bundle(for: machine.id).url.deletingLastPathComponent() == library)
        #expect(await store.volume(of: machine.id)?.isStartup == true)
    }

    @Test func makesACreationOnTheVolumeItNames() async throws {
        var request = MachineRequest(
            name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 32 << 30)
        request.volume = Self.external
        let creation = MachineCreation(request: request)

        try await store.beginCreation(creation, outOfBackups: true)

        #expect(store.stagingBundle(for: creation.id).url.deletingLastPathComponent() == driveLibrary)
        #expect(FileManager.default.fileExists(atPath: store.stagingBundle(for: creation.id).creationRecord.path))
        #expect(try await store.creations().map(\.id) == [creation.id])
        #expect(volumes.bookmarksMade >= 1)
    }

    @Test func aLibraryThatComesBackLosesWhatACutMoveLeft() async throws {
        let machine = configuration()
        try place(machine)
        _ = try await move(machine.id)
        let cut = driveLibrary.appending(path: ".\(VirtualMachineID()).moving", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: cut, withIntermediateDirectories: false,
            attributes: [.creationDate: Date.now.addingTimeInterval(-60)])
        volumes.detach(Self.external)
        _ = try await store.machines()

        volumes.attach(Self.external)
        _ = try await store.machines()

        #expect(await names(in: driveLibrary) == ["\(machine.id).osmate"])
    }

    @Test func protectsEveryLibraryFromShares() async throws {
        let machine = configuration()
        try place(machine)
        _ = try await move(machine.id)

        volumes.detach(Self.external)

        #expect(store.libraryFolders().contains(driveLibrary))
    }
}
