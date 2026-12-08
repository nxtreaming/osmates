import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesStorage
import OSMatesTesting
import Synchronization
import Testing

extension FileMachineStoreTests {
    // Volumes of their own, one shared by the suite, which its tests take one at a time; a test that needs another
    // size or file system attaches its own.
    @Suite(.serialized, .sharedVolume) struct AttachedVolumes {
        let fixture: FileMachineStoreTests
        let shared: AttachedVolume

        init() throws {
            fixture = try FileMachineStoreTests()
            shared = try #require(SharedVolume.current)
        }

        // ADR-0064: a memory snapshot's folder does not exist before its save.
        @Test func readsTheVolumeOfAFolderNotYetMade() async throws {
            let folder = shared.mountPoint.appending(path: "a/b/c", directoryHint: .isDirectory)

            let volume = try FileMachineStore.volume(holding: folder)

            #expect(volume.name == AttachedVolume.name)
            let values = try shared.mountPoint.resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey
            ])
            let important = UInt64(try #require(values.volumeAvailableCapacityForImportantUsage))
            #expect(
                volume.available.distance(to: important).magnitude < 4 << 20, "\(volume.available), \(important)")
            var status = statfs()
            #expect(statfs(shared.mountPoint.path, &status) == 0)
            let free = status.f_bavail * UInt64(status.f_bsize)
            #expect(
                max(volume.free, free) - min(volume.free, free) < 4 << 20,
                "free now, without purgeable space (ADR-0073): \(volume.free), statfs \(free)")
            #expect(!FileManager.default.fileExists(atPath: folder.path))
        }

        // osmatesd reads the library's volume through one URL and turns no run loop that would clear what a URL read.
        @Test func readsTheLibraryVolumesFreeSpaceAfresh() async throws {
            try await AttachedVolume.attach(in: fixture.root, size: "64m") { volume in
                let store = libraryStore(on: volume)

                let before = try await store.libraryVolume()
                let file = volume.mountPoint.appending(path: "written")
                try Data(repeating: 0xA5, count: 16 << 20).write(to: file)
                let handle = try FileHandle(forWritingTo: file)
                try handle.synchronize()
                try handle.close()
                let after = try await store.libraryVolume()

                #expect(after.free + (8 << 20) <= before.free, "\(before.free) bytes free, then \(after.free)")
            }
        }

        @Test func copiesFromTheStartWhateverTheOffset() async throws {
            let source = shared.mountPoint.appending(path: "Win11_Arm64.iso")
            defer { try? FileManager.default.removeItem(at: source) }
            try Data(contentsOf: fixture.baseImage).write(to: source)
            let file = try fixture.handed(source)
            _ = try file.handle.read(upToCount: 1 << 19)
            let store = fixture.store
            let creation = fixture.creation()
            try await store.beginCreation(creation)

            try await store.receive(file, at: store.stagingBundle(for: creation.id).installationMedia) { _, _ in }

            #expect(
                try Data(contentsOf: store.stagingBundle(for: creation.id).installationMedia)
                    == Data(contentsOf: fixture.baseImage))
        }

        @Test func copiesHandedMediaFromAnotherVolumeWithProgress() async throws {
            let source = shared.mountPoint.appending(path: "big.iso")
            defer { try? FileManager.default.removeItem(at: source) }
            var bytes = Data(repeating: 0x5A, count: 8 << 20)
            bytes.replaceSubrange(0..<4, with: Data("ISO!".utf8))
            try bytes.write(to: source)
            let file = try fixture.handed(source)
            let store = fixture.store
            #expect(try await store.size(of: file) == 8 << 20)
            let creation = fixture.creation()
            try await store.beginCreation(creation)
            let reported = Mutex<[(UInt64, UInt64)]>([])

            try await store.receive(file, at: store.stagingBundle(for: creation.id).installationMedia) {
                copied, total in
                reported.withLock { $0.append((copied, total)) }
            }

            #expect(try Data(contentsOf: store.stagingBundle(for: creation.id).installationMedia) == bytes)
            let progress = reported.withLock { $0 }
            #expect(progress.last.map { $0 == (8 << 20, 8 << 20) } == true)
            #expect(progress.allSatisfy { $0.1 == 8 << 20 })
            #expect(zip(progress, progress.dropFirst()).allSatisfy { $0.0 <= $1.0 })
        }

        // macOS's own copyfile on a volume without room for the file: the first failed write ends the copy, which says
        // the volume filled and leaves nothing (ADR-0104 point 11).
        @Test func aHandedCopyOntoAFullVolumeStopsAndLeavesNothing() async throws {
            let store = libraryStore(on: shared)
            let source = fixture.root.appending(path: "big.iso")
            try Data(repeating: 0x42, count: 64 << 20).write(to: source)
            let destination = shared.mountPoint.appending(path: "big.iso")
            defer { try? FileManager.default.removeItem(at: destination) }
            let started = ContinuousClock.now

            await #expect(throws: VolumeFilled(volume: AttachedVolume.name)) {
                try await store.receive(try fixture.handed(source), at: destination) { _, _ in }
            }
            print("A full volume ended the handed copy after \(ContinuousClock.now - started).")
            #expect(!fixture.exists(destination))
        }

        // The move is made in a clone, which a volume of another file system cannot make at once.
        @Test func refusesAMacOSDiskOnAVolumeThatCannotClone() async throws {
            try await AttachedVolume.attach(in: fixture.root, size: "32m", fileSystem: "ExFAT") { volume in
                let store = libraryStore(on: volume)
                let id = VirtualMachineID()
                let bundle = store.bundle(for: id)
                try FileManager.default.createDirectory(at: bundle.url, withIntermediateDirectories: true)
                try Data(repeating: 0, count: 1 << 20).write(to: bundle.rootDisk)

                await #expect(throws: DiskLayoutProblem.volumeCannotClone(AttachedVolume.name)) {
                    try await store.growthPlan(of: id, to: 2 << 20, system: .macOS)
                }
                let plan = try await store.growthPlan(of: id, to: 2 << 20, system: .linux)
                #expect(plan.macOS == nil && plan.current == 1 << 20)
            }
        }

        // An installer's ISO is cloned from an image cache on the library's volume, copied from another (ADR-0156).
        @Test func tellsWhetherAFileIsOnTheLibrarysVolume() async throws {
            let iso = "Images/omarchy/disk.raw"

            #expect(
                await fixture.store.isOnLibraryVolume(fixture.root.appending(path: iso), on: nil), "not made yet")
            #expect(await !fixture.store.isOnLibraryVolume(shared.mountPoint.appending(path: iso), on: nil))
            let link = fixture.root.appending(path: "Linked")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: shared.mountPoint)
            #expect(await !fixture.store.isOnLibraryVolume(link.appending(path: iso), on: nil), "the link's target")
            let onAttached = libraryStore(on: shared)
            #expect(await onAttached.isOnLibraryVolume(shared.mountPoint.appending(path: iso), on: nil))
            #expect(await !onAttached.isOnLibraryVolume(fixture.baseImage, on: nil))
        }

        // A machine made on another volume clones its disc from that volume only (ADR-0152, ADR-0204).
        @Test func tellsWhetherAFileIsOnTheVolumeOfAnotherLibrary() async throws {
            let volumes = FakeHostVolumes(startup: fixture.root)
            volumes.add(HostVolume(url: shared.mountPoint, id: "T7", name: AttachedVolume.name))
            let store = FileMachineStore(
                library: fixture.root.appending(path: "Machines", directoryHint: .isDirectory),
                sshConfiguration: fixture.root.appending(path: "SSH/config"), volumes: volumes)
            let iso = shared.mountPoint.appending(path: "ubuntu.iso")

            #expect(await store.isOnLibraryVolume(iso, on: "T7"), "its library is not made yet")
            #expect(await !store.isOnLibraryVolume(iso, on: nil))
            #expect(await !store.isOnLibraryVolume(fixture.root.appending(path: "ubuntu.iso"), on: "T7"))
            #expect(await !store.isOnLibraryVolume(iso, on: "not attached"))
        }

        func libraryStore(on volume: AttachedVolume) -> FileMachineStore {
            FileMachineStore(
                library: volume.mountPoint.appending(path: "Machines", directoryHint: .isDirectory),
                sshConfiguration: fixture.root.appending(path: "SSH/config"))
        }
    }
}
