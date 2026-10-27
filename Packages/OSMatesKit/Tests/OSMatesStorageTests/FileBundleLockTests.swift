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
        let lease = try await lock.acquire(at: file, holder: WorkerLock(pid: 4321))

        #expect(try JSONDecoder().decode(WorkerLock.self, from: Data(contentsOf: file)) == WorkerLock(pid: 4321))
        #expect(await lock.holder(at: file) == WorkerLock(pid: 4321))
        withExtendedLifetime(lease) {}
    }

    @Test func theLockGoesWithItsLease() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var lease: (any BundleLease)? = try await lock.acquire(at: file, holder: WorkerLock(pid: 4321))
        #expect(lease != nil)

        lease = nil

        // A process another test spawns meanwhile holds the lock for a moment, which acquire's retry waits out.
        let next = try await lock.acquire(at: file, holder: WorkerLock(pid: 1234))
        #expect(await lock.holder(at: file) == WorkerLock(pid: 1234))
        withExtendedLifetime(next) {}
    }

    @Test func aSecondAcquireWhileHeldNamesTheHolder() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let lease = try await lock.acquire(at: file, holder: WorkerLock(pid: 4321))

        await #expect(throws: BundleLockError.held(WorkerLock(pid: 4321))) {
            _ = try await lock.acquire(at: file, holder: WorkerLock(pid: 1234))
        }
        withExtendedLifetime(lease) {}
    }

    // A machine's worker names its build and machine, which another osmatesd names in its refusal (ADR-0093).
    @Test func writesBuildAndMachine() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let holder = WorkerLock(pid: 4321, build: "0.2.0 (aaaa1111)", machine: VirtualMachineID(), name: "debian")
        let lease = try await lock.acquire(at: file, holder: holder)

        #expect(try JSONDecoder().decode(WorkerLock.self, from: Data(contentsOf: file)) == holder)
        withExtendedLifetime(lease) {}
    }

    @Test func aHolderOfAnotherBuildIsNamed() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let holder = WorkerLock(pid: 4321, build: "0.1.0 (bbbb2222)", machine: VirtualMachineID(), name: "debian")
        let lease = try await lock.acquire(at: file, holder: holder)

        await #expect(throws: BundleLockError.held(holder)) {
            _ = try await lock.acquire(at: file, holder: WorkerLock(pid: 1234))
        }
        #expect(await lock.holder(at: file)?.build == "0.1.0 (bbbb2222)")
        withExtendedLifetime(lease) {}
    }

    @Test func noFileHasNoHolder() async {
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(await lock.holder(at: file) == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path), "asking makes no file")
    }
}
