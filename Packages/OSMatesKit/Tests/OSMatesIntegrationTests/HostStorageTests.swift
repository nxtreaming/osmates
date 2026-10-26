import Darwin
import Foundation
import OSMatesStorage
import Synchronization
import Testing

// The platform canary for APFS's cost model, on the host alone (ADR-0053, ADR-0002): after a clone, the first file
// written pays for a data stream of its own in time that grows with its extents, and the other pays nothing; a copy
// gets its own in the copier's call. No machine runs, so it measures APFS, not a guest.
extension IntegrationTests {
    @Suite struct HostStorage {
        let environment = IntegrationEnvironment.current
        let copier = APFSDiskImageCopier()

        // A sparse 1 GiB image in about 113,000 pieces, as 100,000 random 4 KiB writes leave one.
        func fragmentedImage(in folder: URL) throws -> URL {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let image = folder.appending(path: "disk.img")
            FileManager.default.createFile(atPath: image.path, contents: nil)
            try #require(truncate(image.path, 1 << 30) == 0)
            try IntegrationEnvironment.scatter(image, writes: 100_000)
            return image
        }

        func folder(_ name: String) throws -> URL {
            let environment = try #require(environment)
            return environment.workDirectory.appending(
                path: "host-storage-\(name)-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        }

        @Test(.timeLimit(.minutes(5)))
        func copyPaysTheSplit() async throws {
            let folder = try folder("copy")
            defer { try? FileManager.default.removeItem(at: folder) }
            let image = try fragmentedImage(in: folder)
            let copy = folder.appending(path: "copy.img")
            let stream = try IntegrationEnvironment.cloneID(of: image)

            let split = try copier.clone(image, to: copy)
            let next = try IntegrationEnvironment.timedRewrite(image)

            #expect(try IntegrationEnvironment.cloneID(of: copy) != stream)
            #expect(try IntegrationEnvironment.cloneID(of: image) == stream)
            #expect(try IntegrationEnvironment.fullClones(of: image) == 1)
            #expect(next < split / 10, "the source's next write took \(next), the copy's split \(split)")
            print(
                "HostStorage: \(try await IntegrationEnvironment.extents(of: image)) extents, the copy's split "
                    + "\(split), the source's next write \(next).")
        }

        @Test(.timeLimit(.minutes(5)))
        func sharedImagePaysBeforeUse() async throws {
            let folder = try folder("shared")
            defer { try? FileManager.default.removeItem(at: folder) }
            let image = try fragmentedImage(in: folder)
            let clone = folder.appending(path: "clone.img")
            #expect(copyfile(image.path, clone.path, nil, copyfile_flags_t(COPYFILE_CLONE_FORCE)) == 0)

            let split = try #require(try copier.separate(clone))
            let next = try IntegrationEnvironment.timedRewrite(image)

            #expect(try IntegrationEnvironment.fullClones(of: clone) == 1)
            #expect(try copier.separate(clone) == nil)
            #expect(next < split / 10, "the source's next write took \(next), the clone's split \(split)")
            print("HostStorage: a shared image split in \(split), its source's next write took \(next).")
        }

        // A growth truncates a stopped disk that shares its data with a snapshot (ADR-0088): whether the truncation
        // pays ADR-0053's split, and what the next write takes after it, for the ADR.
        @Test(.timeLimit(.minutes(5)))
        func growsADiskThatSharesItsData() async throws {
            let folder = try folder("grow")
            defer { try? FileManager.default.removeItem(at: folder) }
            let image = try fragmentedImage(in: folder)
            let snapshot = folder.appending(path: "snapshot.img")
            #expect(copyfile(image.path, snapshot.path, nil, copyfile_flags_t(COPYFILE_CLONE_FORCE)) == 0)
            let stream = try IntegrationEnvironment.cloneID(of: image)
            let extents = try await IntegrationEnvironment.extents(of: image)

            let truncation = try ContinuousClock().measure {
                try IntegrationEnvironment.grow(image, to: 2 << 30)
            }
            let split = try IntegrationEnvironment.cloneID(of: image) != stream
            let next = try IntegrationEnvironment.timedRewrite(image)

            #expect(try FileManager.default.attributesOfItem(atPath: image.path)[.size] as? UInt64 == 2 << 30)
            #expect(try FileManager.default.attributesOfItem(atPath: snapshot.path)[.size] as? UInt64 == 1 << 30)
            print(
                "HostStorage: growing a disk of \(extents) extents that shares its data took \(truncation), "
                    + (split ? "with" : "without") + " a data stream of its own; its next write took \(next).")
        }

        @Test(.timeLimit(.minutes(5)))
        func failsWithoutClones() async throws {
            let environment = try #require(environment)
            let unique = UUID().uuidString.prefix(8).lowercased()
            let volume = try ImageVolume.attach(
                size: "64m", named: "OSMEXFAT", at: environment.workDirectory.appending(path: "exfat-\(unique).dmg"),
                fileSystem: "ExFAT")
            defer { volume.eject() }
            let image = try volume.fill("disk.img", bytes: 8 << 20)
            let copy = volume.mountPoint.appending(path: "copy.img")

            let started = ContinuousClock.now
            #expect(throws: StorageError.cannotClone(image.path)) { try copier.clone(image, to: copy) }

            #expect(ContinuousClock.now - started < .seconds(1), "at once, without copying the data")
            #expect(!FileManager.default.fileExists(atPath: copy.path))
        }

        @Test(.timeLimit(.minutes(5)))
        func trashThrottles() async throws {
            let folder = try folder("trash")
            defer { try? FileManager.default.removeItem(at: folder) }
            let image = try fragmentedImage(in: folder)
            let copy = folder.appending(path: "copy.img")
            _ = try copier.clone(image, to: copy)
            let trash = LibraryTrash(library: folder)

            try trash.discard(copy)
            #expect(!FileManager.default.fileExists(atPath: copy.path))
            await trash.settle()

            #expect(((try? FileManager.default.contentsOfDirectory(atPath: trash.folder.path)) ?? []).isEmpty)
            #expect(try IntegrationEnvironment.fullClones(of: image) == 1)
        }

        // As many pieces as the Windows suite's disk, about 800,000 from 480,000 scattered writes, where an eighth of
        // the free space holds them: the copy's split leaves nothing for the next sync, and after the hold and while
        // the trash removes the copy, a write and sync of the source of a second or more comes only with one of a file
        // that shares nothing, which the host's own stalls reach as well. What the trash would cause across the volume
        // is not the host's: the other file stays under a second while the trash works, or under its own longest in
        // the minute before the hold (ADR-0053).
        @Test(.timeLimit(.minutes(20)))
        func splitAndTrashKeepSyncsShort() async throws {
            let folder = try folder("density")
            defer { try? FileManager.default.removeItem(at: folder) }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let free = try folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity ?? 0
            let writes = min(480_000, free / 8 / IntegrationEnvironment.block)
            let image = folder.appending(path: "disk.img")
            FileManager.default.createFile(atPath: image.path, contents: nil)
            try #require(truncate(image.path, off_t(writes * IntegrationEnvironment.block * 8)) == 0)
            try IntegrationEnvironment.scatter(image, writes: writes)
            let extents = try await IntegrationEnvironment.extents(of: image)
            let elsewhere = folder.appending(path: "elsewhere.img")
            try Data(count: 256 << 20).write(to: elsewhere)
            let copy = folder.appending(path: "copy.img")

            let source = try SyncedWriter(image)
            let unrelated = try SyncedWriter(elsewhere)
            defer {
                source.stop()
                unrelated.stop()
            }
            let waited = try await SyncedWriter.waitForQuiet(source, unrelated)
            let control = ContinuousClock.now
            try await Task.sleep(for: .seconds(60))
            var split = Duration.zero
            var sync = Duration.zero
            let held = ContinuousClock.now
            try await source.hold {
                split = try copier.clone(image, to: copy)
                sync = try IntegrationEnvironment.timedSync(copy)
            }
            let resumed = ContinuousClock.now
            try await Task.sleep(for: .seconds(10))
            let trash = LibraryTrash(library: folder)
            let discarded = ContinuousClock.now
            try trash.discard(copy)
            await trash.settle()
            let removed = ContinuousClock.now
            source.stop()
            // Freeing an image in this many pieces keeps APFS busy after the unlink returns, which would slow the next
            // test's syncs: the test ends once the other file syncs at half its rate before the hold, or 3 minutes on.
            let rate = unrelated.count(from: held - .seconds(30), to: held) / 6
            try FileManager.default.removeItem(at: image)
            let freed = ContinuousClock.now
            while ContinuousClock.now - freed < .seconds(180) {
                try await Task.sleep(for: .seconds(5))
                if unrelated.count(from: .now - .seconds(5), to: .now) * 2 >= rate { break }
            }
            let settled = ContinuousClock.now - freed
            unrelated.stop()

            #expect(source.failure == nil && unrelated.failure == nil, "\(source.failure ?? unrelated.failure ?? "")")
            #expect(sync < split / 10, "the copy's sync after the split took \(sync), the split \(split)")
            let alone = source.stalls(from: resumed, to: removed).filter {
                unrelated.longest(overlapping: $0.end - $0.took...$0.end) < $0.took / 2
            }
            #expect(alone.isEmpty, "writes and syncs of the source alone: \(alone.map(\.took))")
            let beforeHold = unrelated.longest(from: control, to: held)
            let duringTrash = unrelated.longest(from: discarded, to: removed)
            #expect(
                duringTrash < .seconds(1) || duringTrash <= beforeHold,
                "the other file's write and sync took \(duringTrash) in the trash, \(beforeHold) before the hold")
            let phases = [
                ("the minute before the hold", control, held), ("the 10 s after it", resumed, discarded),
                ("the trash's \(removed - discarded)", discarded, removed),
            ]
            print(
                "HostStorage: \(extents) extents, quiet after \(waited); the copy's split \(split), its sync then \(sync)."
            )
            for (phase, start, end) in phases {
                print(
                    "HostStorage: \(phase): the source \(source.summary(from: start, to: end)); "
                        + "the other file \(unrelated.summary(from: start, to: end)).")
            }
            print("HostStorage: the other file's rate came back \(settled) after the image was freed.")
        }
    }
}

// Writes 1 MiB at a random 1 MiB offset of the file's first 256 MiB and syncs it with F_FULLFSYNC, again and again, as
// the Windows suite's load does through the engine, on a thread of its own; keeps when each sync ended and how long the
// write and sync took.
final class SyncedWriter: Sendable {
    private struct State {
        var isHeld = false
        var isIdle = false
        var isStopped = false
        var failure: String?
        var writes: [(end: ContinuousClock.Instant, took: Duration)] = []
    }

    private let state = Mutex(State())

    init(_ url: URL) throws {
        let descriptor = open(url.path, O_RDWR)
        try #require(descriptor >= 0)
        let units = max(1, min(256, Int(lseek(descriptor, 0, SEEK_END) >> 20)))
        Thread { [self] in
            defer { close(descriptor) }
            let buffer = [UInt8](repeating: 0x5A, count: 1 << 20)
            while true {
                let writes = state.withLock { state -> Bool? in
                    guard !state.isStopped, state.failure == nil else { return nil }
                    state.isIdle = state.isHeld
                    return !state.isHeld
                }
                guard let writes else { return }
                guard writes else {
                    usleep(1000)
                    continue
                }
                let started = ContinuousClock.now
                let offset = off_t(Int.random(in: 0..<units)) << 20
                guard pwrite(descriptor, buffer, buffer.count, offset) == buffer.count,
                    fcntl(descriptor, F_FULLFSYNC) != -1
                else {
                    let reason = String(cString: strerror(errno))
                    state.withLock { $0.failure = reason }
                    return
                }
                let ended = ContinuousClock.now
                state.withLock { $0.writes.append((ended, ended - started)) }
            }
        }.start()
    }

    var failure: String? {
        state.withLock { $0.failure }
    }

    func stop() {
        state.withLock { $0.isStopped = true }
    }

    // What ended in the range.
    func longest(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Duration {
        state.withLock { $0.writes.filter { (start...end).contains($0.end) }.map(\.took).max() ?? .zero }
    }

    func longest(overlapping range: ClosedRange<ContinuousClock.Instant>) -> Duration {
        state.withLock { state in
            state.writes.filter { $0.end >= range.lowerBound && $0.end - $0.took <= range.upperBound }.map(\.took)
                .max() ?? .zero
        }
    }

    func count(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Int {
        state.withLock { $0.writes.count { (start...end).contains($0.end) } }
    }

    // Of what ended in the range: how many, the 99th percentile, the longest, and how many took half a second or more.
    func summary(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> String {
        let took = state.withLock { $0.writes.filter { (start...end).contains($0.end) }.map(\.took) }.sorted()
        guard let longest = took.last else { return "no write" }
        let percentile = took[took.count * 99 / 100]
        let long = took.count { $0 >= .milliseconds(500) }
        let milliseconds = { (value: Duration) in Int((value / .milliseconds(1)).rounded()) }
        return "\(took.count) writes, p99 \(milliseconds(percentile)) ms, longest \(milliseconds(longest)) ms, "
            + "\(long) of 0.5 s or more"
    }

    // Writes and syncs of a second or more, or of `least`, that ended in the range.
    func stalls(
        from start: ContinuousClock.Instant, to end: ContinuousClock.Instant, atLeast least: Duration = .seconds(1)
    ) -> [(end: ContinuousClock.Instant, took: Duration)] {
        state.withLock { $0.writes.filter { (start...end).contains($0.end) && $0.took >= least } }
    }

    // As the suites wait before each step: 30 seconds with no write and sync of half a second, for up to 5 minutes.
    static func waitForQuiet(_ writers: SyncedWriter...) async throws -> Duration {
        let started = ContinuousClock.now
        var since = started
        while ContinuousClock.now - since < .seconds(30) {
            try await Task.sleep(for: .seconds(1))
            let stalls = writers.compactMap { $0.stalls(from: since, to: .now, atLeast: .milliseconds(500)).last?.end }
            if let stalled = stalls.max() {
                since = stalled
            }
            try #require(ContinuousClock.now - started < .seconds(300), "the host did not settle in 5 minutes")
        }
        return ContinuousClock.now - started
    }

    // No write is in flight while `body` runs, as in the engine's hold.
    func hold(_ body: () throws -> Void) async throws {
        state.withLock { $0.isHeld = true }
        defer { state.withLock { $0.isHeld = false } }
        while !state.withLock({ $0.isIdle || $0.isStopped || $0.failure != nil }) {
            try await Task.sleep(for: .milliseconds(1))
        }
        try body()
    }
}
