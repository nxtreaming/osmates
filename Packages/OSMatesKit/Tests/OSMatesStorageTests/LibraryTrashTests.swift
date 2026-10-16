import Darwin
import Foundation
import Synchronization
import Testing

@testable import OSMatesStorage

// Deletes leave at once and go in the background, one at a time, with throttled I/O (ADR-0053).
@Suite(.timeLimit(.minutes(1))) final class LibraryTrashTests {
    let library: URL

    init() throws {
        library = FileManager.default.temporaryDirectory.appending(
            path: "osmates-trash-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: library)
    }

    // A removal that waits until the test opens the gate.
    final class Gate: Sendable {
        private let state = Mutex(
            (isOpen: false, removed: [String](), policies: [Int32](), inside: 0, most: 0, attempts: 0))

        func open() {
            state.withLock { $0.isOpen = true }
        }

        var removed: [String] { state.withLock { $0.removed } }
        var policies: [Int32] { state.withLock { $0.policies } }
        var mostAtOnce: Int { state.withLock { $0.most } }
        var attempts: Int { state.withLock { $0.attempts } }

        func remove(_ url: URL) throws {
            state.withLock { state in
                state.attempts += 1
                state.inside += 1
                state.most = max(state.most, state.inside)
                state.policies.append(getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD))
            }
            while !state.withLock({ $0.isOpen }) {
                usleep(1000)
            }
            usleep(5000)
            try FileManager.default.removeItem(at: url)
            state.withLock { state in
                state.inside -= 1
                state.removed.append(url.lastPathComponent)
            }
        }
    }

    func item(_ name: String, bytes: Int = 4096) throws -> URL {
        let folder = library.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 7, count: bytes).write(to: folder.appending(path: "disk.img"))
        return folder
    }

    var trashed: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: library.appending(path: ".trash").path)) ?? []
    }

    @Test func discardsAtOnceAndRemovesInTheBackground() async throws {
        let gate = Gate()
        let trash = LibraryTrash(library: library, remove: gate.remove)
        let bundle = try item("dev.osmate")

        try trash.discard(bundle)

        #expect(!FileManager.default.fileExists(atPath: bundle.path))
        #expect(trashed.count == 1)
        gate.open()
        await trash.settle()
        #expect(trashed.isEmpty)
        #expect(gate.removed.count == 1)
    }

    // APFS frees nothing for a file whose data a clone still shares, so it goes at once and its twin keeps the data.
    @Test func unlinksAFileThatStillSharesItsDataAtOnce() async throws {
        let gate = Gate()
        let trash = LibraryTrash(library: library, remove: gate.remove)
        let twin = library.appending(path: "disk.img")
        try Data(repeating: 9, count: 1 << 20).write(to: twin)
        let clone = library.appending(path: "clone.img")
        try DiskImageFile.copy(twin, to: clone)

        try trash.discard(clone)

        #expect(!FileManager.default.fileExists(atPath: clone.path))
        #expect(trashed.isEmpty, "nothing left to remove")
        #expect(try Data(contentsOf: twin) == Data(repeating: 9, count: 1 << 20))
        #expect(try DiskImageFile.fullClones(of: twin) == 1)
    }

    @Test func resumesWhatAnEarlierDaemonLeft() async throws {
        let leftover = library.appending(path: ".trash/\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 4096).write(to: leftover.appending(path: "disk.img"))
        let trash = LibraryTrash(library: library)

        trash.resume()
        await trash.settle()

        #expect(trashed.isEmpty)
    }

    @Test func keepsAnItemItCannotRemoveForTheNextStart() async throws {
        struct Refused: Error {}
        let failing = LibraryTrash(library: library) { _ in throw Refused() }
        try failing.discard(try item("dev.osmate"))
        await failing.settle()
        #expect(trashed.count == 1)

        let next = LibraryTrash(library: library)
        next.resume()
        await next.settle()
        #expect(trashed.isEmpty)
    }

    @Test func removesWithThrottledIO() async throws {
        let gate = Gate()
        gate.open()
        let trash = LibraryTrash(library: library, remove: gate.remove)

        try trash.discard(try item("dev.osmate"))
        await trash.settle()

        #expect(gate.policies == [IOPOL_THROTTLE])
    }

    // A running clone's staged copy shares its data with the clone's disk; it goes at once and the rest waits.
    @Test func unlinksASharedFileInADiscardedFolderAtOnce() async throws {
        let gate = Gate()
        let trash = LibraryTrash(library: library, remove: gate.remove)
        let twin = library.appending(path: "disk.img")
        try Data(repeating: 5, count: 1 << 20).write(to: twin)
        let staged = library.appending(path: "dev.osmate/snapshots/.staged", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        try DiskImageFile.copy(twin, to: staged.appending(path: "disk.img"))
        try Data(repeating: 6, count: 4096).write(to: staged.appending(path: "nvram.bin"))

        try trash.discard(library.appending(path: "dev.osmate", directoryHint: .isDirectory))

        #expect(try DiskImageFile.fullClones(of: twin) == 1)
        let waiting = try #require(trashed.first)
        let left = FileManager.default.enumerator(atPath: library.appending(path: ".trash/\(waiting)").path)?
            .compactMap { $0 as? String }.filter { $0.hasSuffix(".img") || $0.hasSuffix(".bin") }
        #expect(left == ["snapshots/.staged/nvram.bin"])
        gate.open()
        await trash.settle()
        #expect(trashed.isEmpty)
        #expect(try Data(contentsOf: twin) == Data(repeating: 5, count: 1 << 20))
    }

    @Test func removesOneItemAtATime() async throws {
        let gate = Gate()
        let trash = LibraryTrash(library: library, remove: gate.remove)

        for name in ["a.osmate", "b.osmate", "c.osmate"] {
            try trash.discard(try item(name))
        }
        gate.open()
        await trash.settle()

        #expect(gate.removed.count == 3)
        #expect(gate.mostAtOnce == 1)
        #expect(trashed.isEmpty)
    }
}
