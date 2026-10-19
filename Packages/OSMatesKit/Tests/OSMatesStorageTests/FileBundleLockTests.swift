import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesStorage
import Testing

// flock(2)'s locks conflict between two opens in one process too, so one process can hold and ask.
@Suite(.timeLimit(.minutes(1))) struct FileBundleLockTests {
    let folder = FileManager.default.temporaryDirectory.appending(
        path: "osmates-lock-\(UUID().uuidString)", directoryHint: .isDirectory)
    let lock = FileBundleLock()

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    var file: URL { folder.appending(path: "worker.lock") }

    @Test func acquireWritesTheHoldersProcess() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let lease = try await lock.acquire(at: file, holder: 4321)

        #expect(try JSONDecoder().decode(WorkerLock.self, from: Data(contentsOf: file)) == WorkerLock(pid: 4321))
        #expect(await lock.holder(at: file) == WorkerLock(pid: 4321))
        withExtendedLifetime(lease) {}
    }

    @Test func theLockGoesWithItsLease() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var lease: (any BundleLease)? = try await lock.acquire(at: file, holder: 4321)
        #expect(lease != nil)

        lease = nil

        // A process another test spawns meanwhile holds the lock for a moment, which acquire's retry waits out.
        let next = try await lock.acquire(at: file, holder: 1234)
        #expect(await lock.holder(at: file) == WorkerLock(pid: 1234))
        withExtendedLifetime(next) {}
    }

    @Test func aSecondAcquireWhileHeldNamesTheHolder() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let lease = try await lock.acquire(at: file, holder: 4321)

        await #expect(throws: BundleLockError.held(WorkerLock(pid: 4321))) {
            _ = try await lock.acquire(at: file, holder: 1234)
        }
        withExtendedLifetime(lease) {}
    }

    @Test func noFileHasNoHolder() async {
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(await lock.holder(at: file) == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path), "asking makes no file")
    }
}
