import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesStorage

// Another process's exclusive flock on a file, as Virtualization.framework's service holds a running machine's disk
// (ADR-0124 point 1). It ends with the test's `stop()` or after a minute.
final class LockHolder {
    private let process = Process()

    init(_ file: URL) throws {
        process.executableURL = URL(filePath: "/usr/bin/lockf")
        process.arguments = ["-k", file.path, "/bin/sleep", "60"]
        try process.run()
        let deadline = ContinuousClock.now + .seconds(10)
        while !Self.isLocked(file), ContinuousClock.now < deadline {
            usleep(10_000)
        }
    }

    static func isLocked(_ file: URL) -> Bool {
        let descriptor = open(file.path, O_RDONLY | O_SHLOCK | O_NONBLOCK)
        guard descriptor >= 0 else { return errno == EWOULDBLOCK }
        close(descriptor)
        return false
    }

    // Not waitUntilExit: it has blocked a test for 20 minutes after lockf had exited, past the test's time limit.
    func stop() {
        process.terminate()
        let deadline = ContinuousClock.now + .seconds(10)
        while process.isRunning, ContinuousClock.now < deadline {
            usleep(10_000)
        }
    }
}

// Listings read sizes without opening a disk; bundles stay out of backups (ADR-0124).
extension FileMachineStoreTests {
    static let backupAttribute = "com.apple.metadata:com_apple_backup_excludeItem"

    // Read on a new URL, which keeps no value it read before, and as the attribute Time Machine reads.
    func backupExclusion(of folder: URL) throws -> (key: Bool, attribute: Bool) {
        let key = try URL(filePath: folder.path).resourceValues(forKeys: [.isExcludedFromBackupKey])
        let hasAttribute = getxattr(folder.path, Self.backupAttribute, nil, 0, 0, XATTR_NOFOLLOW) >= 0
        return (key.isExcludedFromBackup == true, hasAttribute)
    }

    func isExcludedFromBackup(_ folder: URL) throws -> Bool {
        let read = try backupExclusion(of: folder)
        #expect(read.key == read.attribute, "\(folder.lastPathComponent)")
        return read.key
    }

    // The key's setter writes the attribute, then again from a queue, so a folder switched back can show the first
    // value again for milliseconds to seconds (macOS 27). Read at each change of its attributes.
    func isExcludedFromBackup(_ folder: URL, settlingAt expected: Bool) async throws -> Bool {
        let descriptor = open(folder.path, O_EVTONLY)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let (changes, continuation) = AsyncStream.makeStream(of: Void.self)
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: .attrib, queue: .global())
        source.setEventHandler { continuation.yield() }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        defer { source.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 40) { continuation.finish() }
        var read = try backupExclusion(of: folder)
        var waiting = changes.makeAsyncIterator()
        while read != (expected, expected), await waiting.next() != nil {
            read = try backupExclusion(of: folder)
        }
        continuation.finish()
        #expect(read.key == read.attribute, "\(folder.lastPathComponent)")
        return read.key
    }

    @Test func describesAMachineWhoseDisksAreLockedExclusively() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let record = try await snapshot("warm", of: configuration)
        let holders = try [LockHolder(bundle.rootDisk), LockHolder(bundle.snapshot(record.id).rootDisk)]
        defer { for holder in holders { holder.stop() } }
        #expect(LockHolder.isLocked(bundle.rootDisk) && LockHolder.isLocked(bundle.snapshot(record.id).rootDisk))

        #expect(try await store.machines() == [configuration])
        #expect(try await store.machine(configuration.id) == configuration)
        #expect(try await store.snapshots(of: configuration.id) == [record])
        let details = await store.details(of: record, of: configuration.id, includingReclaimableBytes: true)
        #expect(details.reclaimableBytes != nil)
        let snapshotFiles = try #require(details.space)
        let duSnapshot = try await BundleSpaceTests.du(["-sk"], bundle.snapshot(record.id).url) * 1024
        #expect(duSnapshot >= snapshotFiles.allocated && duSnapshot - snapshotFiles.allocated <= 1024)
        var status = stat()
        #expect(stat(bundle.rootDisk.path, &status) == 0)
        let disk = try #require(await store.diskUsage(of: configuration.id))
        #expect(disk.size == UInt64(status.st_size) && disk.allocated == UInt64(status.st_blocks) * 512)
        let space = try #require(await store.space(of: configuration.id))
        let du = try await BundleSpaceTests.du(["-sk"], bundle.url) * 1024
        #expect(du >= space.bundle.allocated && du - space.bundle.allocated <= 1024)
        #expect(space.snapshot(record.id) == snapshotFiles)
        #expect(LockHolder.isLocked(bundle.rootDisk), "the lock held throughout")
    }

    @Test func keepsBundlesOutOfBackups() async throws {
        let first = try await store.create(configuration(name: "one"), rootDiskFrom: baseImage, seed: seed)
        let second = try await store.create(configuration(name: "two"), rootDiskFrom: baseImage, seed: seed)
        let creation = creation()
        try await store.beginCreation(creation, outOfBackups: false)
        let staging = store.stagingBundle(for: creation.id).url
        for folder in [first.url, second.url, staging] {
            #expect(try !isExcludedFromBackup(folder))
        }
        let notes = library.appending(path: "notes", directoryHint: .isDirectory)
        let foo = library.appending(path: ".foo.creating", directoryHint: .isDirectory)
        for folder in [notes, foo] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try FileMachineStore.setExcludedFromBackup(true, foo)

        try await store.keepBundles(outOfBackups: true)

        for folder in [first.url, second.url, staging] {
            #expect(try isExcludedFromBackup(folder))
        }
        #expect(try !isExcludedFromBackup(library), "the library's folder is left alone")
        #expect(try !isExcludedFromBackup(notes), "a name OSMates did not make is left alone")
        try await store.keepBundles(outOfBackups: false)
        #expect(try isExcludedFromBackup(foo), "a name OSMates did not make is left alone")
    }

    @Test func putsBundlesBackInBackups() async throws {
        let first = try await store.create(configuration(name: "one"), rootDiskFrom: baseImage, seed: seed)
        let creation = creation()
        try await store.beginCreation(creation, outOfBackups: true)
        let staging = store.stagingBundle(for: creation.id).url
        try await store.keepBundles(outOfBackups: true)

        try await store.keepBundles(outOfBackups: false)

        for folder in [first.url, staging] {
            #expect(try await !isExcludedFromBackup(folder, settlingAt: false))
        }
    }

    @Test func aStagingBundleCarriesTheExclusionIntoTheLibrary() async throws {
        for excluded in [true, false] {
            let creation = creation("made-\(excluded)")
            try await store.beginCreation(creation, outOfBackups: excluded)
            let machine = configuration(name: "made-\(excluded)")
            var staged = machine
            staged.id = creation.id
            try await store.stage(staged, rootDiskFrom: baseImage, seed: seed, firmware: nil)
            try await store.commitStaged(creation.id)
            #expect(try isExcludedFromBackup(store.bundle(for: creation.id).url) == excluded)

            let source = configuration(name: "source-\(excluded)")
            _ = try await store.create(source, rootDiskFrom: baseImage, seed: seed)
            let clone = try await store.clone(
                configuration(name: "clone-\(excluded)"), from: source.id, files: nil, seed: nil,
                outOfBackups: excluded)
            #expect(try isExcludedFromBackup(clone.url) == excluded)
        }
    }

    // A creation that joined the library between the listing and the change.
    @Test func followsAStagingBundleThatJoinedMeanwhile() async throws {
        let creation = creation()
        try await store.beginCreation(creation, outOfBackups: false)
        let listed = store.stagingBundle(for: creation.id).url
        var staged = configuration(name: "joined")
        staged.id = creation.id
        try await store.stage(staged, rootDiskFrom: baseImage, seed: seed, firmware: nil)
        try await store.commitStaged(creation.id)
        let gone = store.stagingBundle(for: VirtualMachineID()).url

        try store.keepBundles([listed, gone], outOfBackups: true)

        #expect(try isExcludedFromBackup(store.bundle(for: creation.id).url))
    }

    // What waits to be deleted never goes into a backup, whatever the setting.
    @Test func keepsTheTrashOutOfBackups() async throws {
        let configuration = configuration()
        _ = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try await store.keepBundles(outOfBackups: false)

        try await store.delete(configuration.id)
        #expect(try isExcludedFromBackup(store.trash.folder))
        try await store.keepBundles(outOfBackups: false)
        #expect(try isExcludedFromBackup(store.trash.folder), "also with backups on")

        try FileMachineStore.setExcludedFromBackup(false, store.trash.folder)
        store.trash.resume()
        #expect(try await isExcludedFromBackup(store.trash.folder, settlingAt: true))
        await store.trash.settle()
    }
}
