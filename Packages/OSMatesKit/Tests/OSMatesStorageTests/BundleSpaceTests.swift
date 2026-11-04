import Darwin
import Foundation
import OSMatesDomain
import OSMatesStorage
import Testing

// A bundle's space as du counts it: allocated as `du -sk`, logical as the sum of st_size (ADR-0124 point 5).
@Suite(.timeLimit(.minutes(1))) final class BundleSpaceTests {
    let root: URL
    let folder: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-space-\(UUID().uuidString)", directoryHint: .isDirectory)
        folder = root.appending(path: "dev.osmate", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    // A 1 GiB sparse disk with 3 MiB written at scattered offsets, its APFS clone, a hard link to it, small files in
    // nested folders, and a symbolic link to a large file outside, which du does not follow.
    func makeBundle() throws {
        let disk = folder.appending(path: "disk.img")
        try Self.sparse(disk, size: 1 << 30, writes: [0, 300 << 20, (1 << 30) - (1 << 20)])
        let clone = folder.appending(path: "clone.img")
        #expect(copyfile(disk.path, clone.path, nil, copyfile_flags_t(COPYFILE_CLONE)) == 0)
        #expect(link(disk.path, folder.appending(path: "disk-link.img").path) == 0)
        let nested = folder.appending(path: "tpm/state", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        for (index, size) in [160, 96, 1, 5, 1000].enumerated() {
            try Data(repeating: 7, count: size).write(to: nested.appending(path: "f\(index)"))
        }
        try Data("{}".utf8).write(to: folder.appending(path: "config.json"))
        let outside = root.appending(path: "outside.img")
        try Self.sparse(outside, size: 64 << 20, writes: [0])
        try FileManager.default.createSymbolicLink(
            at: folder.appending(path: "outside-link"), withDestinationURL: outside)
    }

    static func sparse(_ file: URL, size: Int64, writes offsets: [Int64]) throws {
        let descriptor = open(file.path, O_CREAT | O_RDWR | O_TRUNC, 0o644)
        #expect(descriptor >= 0)
        defer { close(descriptor) }
        #expect(ftruncate(descriptor, off_t(size)) == 0)
        let chunk = [UInt8](repeating: 0xA5, count: 1 << 20)
        for offset in offsets {
            #expect(chunk.withUnsafeBytes { pwrite(descriptor, $0.baseAddress, $0.count, off_t(offset)) } == 1 << 20)
        }
        #expect(fsync(descriptor) == 0)
    }

    // `du`'s first column for the folder, in its units.
    static func du(_ arguments: [String], _ folder: URL) throws -> UInt64 {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/du")
        process.arguments = arguments + [folder.path]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        return try #require(text.split(whereSeparator: \.isWhitespace).first.flatMap { UInt64($0) })
    }

    // Every entry's lstat, as FileManager lists them, a file with several names once.
    static func lstatSum(_ folder: URL) throws -> (bytes: UInt64, entries: UInt64) {
        let paths =
            [folder.path]
            + (FileManager.default.subpaths(atPath: folder.path) ?? []).map {
                folder.appending(path: $0).path
            }
        var seen: Set<[UInt64]> = []
        var total: (bytes: UInt64, entries: UInt64) = (0, 0)
        for path in paths {
            var status = stat()
            #expect(lstat(path, &status) == 0)
            if status.st_mode & S_IFMT != S_IFDIR, status.st_nlink > 1,
                !seen.insert([UInt64(bitPattern: Int64(status.st_dev)), status.st_ino]).inserted
            {
                continue
            }
            total.bytes += UInt64(status.st_size)
            total.entries += 1
        }
        return total
    }

    @Test func countsAllocatedAsDuDoes() throws {
        try makeBundle()

        let space = try #require(BundleSpace.measure(folder))

        let du = try Self.du(["-sk"], folder) * 1024
        #expect(du >= space.bundle.allocated && du - space.bundle.allocated <= 1024, "du \(du), \(space.bundle)")
        #expect(space.bundle.allocated >= 6 << 20, "the disk's data and its clone's")
        #expect(space.bundle.allocated < 16 << 20, "not the disk's size, the link's target or the hard link again")
    }

    @Test func countsLogicalAsTheSumOfSizes() throws {
        try makeBundle()

        let space = try #require(BundleSpace.measure(folder))

        let sum = try Self.lstatSum(folder)
        #expect(space.bundle.logical == sum.bytes)
        let rounded = try Self.du(["-As"], folder) * 512
        #expect(rounded >= space.bundle.logical && rounded - space.bundle.logical <= 511 * sum.entries)
    }

    @Test func givesEachSnapshotItsPart() throws {
        try makeBundle()
        let bundle = MachineBundle(url: folder)
        let (first, second, staged) = (UUID(), UUID(), UUID())
        for (id, megabytes) in [(first, 2), (second, 5)] {
            let snapshot = bundle.snapshot(id).url
            try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
            try Self.sparse(
                snapshot.appending(path: "disk.img"), size: 1 << 30,
                writes: (0..<megabytes).map { Int64($0) * (50 << 20) })
        }
        let creating = bundle.stagedSnapshot(staged).url
        try FileManager.default.createDirectory(at: creating, withIntermediateDirectories: true)
        try Self.sparse(creating.appending(path: "disk.img"), size: 1 << 30, writes: [0, 10 << 20])

        let space = try #require(BundleSpace.measure(folder))

        #expect(Set(space.snapshots.map(\.id)) == [first, second], "a staged snapshot is no snapshot")
        for id in [first, second] {
            let du = try Self.du(["-sk"], bundle.snapshot(id).url) * 1024
            let part = try #require(space.snapshot(id)).allocated
            #expect(du >= part && du - part <= 1024, "\(id): du \(du), \(part)")
            #expect(BundleSpace.measureSnapshot(bundle.snapshot(id).url)?.allocated == part)
        }
        let du = try Self.du(["-sk"], folder) * 1024
        #expect(du >= space.bundle.allocated && du - space.bundle.allocated <= 1024)
        let stagedPart = try #require(BundleSpace.measureSnapshot(creating)).allocated
        #expect(space.bundle.allocated >= space.snapshotsTotal.allocated + stagedPart)
    }

    // A file a running machine replaces, or a snapshot's folder its commit renames, goes during the walk; the folder
    // itself gone, or anything else unreadable, leaves the figure unknown.
    @Test func skipsAnEntryThatWentAway() {
        #expect(BundleSpace.step(FTS_NS, errno: ENOENT, level: 2) == .skip)
        #expect(BundleSpace.step(FTS_DNR, errno: ENOENT, level: 2) == .skip)
        #expect(BundleSpace.step(FTS_NS, errno: ENOENT, level: 0) == .fail)
        #expect(BundleSpace.step(FTS_DNR, errno: ENOENT, level: 0) == .fail)
        #expect(BundleSpace.step(FTS_NS, errno: EACCES, level: 1) == .fail)
        #expect(BundleSpace.step(FTS_ERR, errno: EIO, level: 1) == .fail)
        #expect(BundleSpace.step(FTS_DNR, errno: EACCES, level: 1) == .fail)
        #expect(BundleSpace.step(FTS_DP, errno: 0, level: 1) == .skip)
        #expect(BundleSpace.step(FTS_F, errno: 0, level: 1) == .add)
        #expect(BundleSpace.step(FTS_SL, errno: 0, level: 1) == .add)
    }

    // As fts(3) gives a snapshot deleted and a staged one committed after `snapshots` was read: each comes back as
    // FTS_DNR with ENOENT and no FTS_DP.
    @Test func aSnapshotThatWentMidWalkLeavesTheRestCounted() {
        let (deleted, committed, kept) = (UUID(), UUID(), UUID())
        let entry = SpaceUsage(logical: 100, allocated: 4096)
        let disk = SpaceUsage(logical: 1 << 30, allocated: 3 << 20)
        var totals = BundleSpace.Totals(snapshotsFolder: "snapshots")
        let walk: [(Int32, Int, String, SpaceUsage?)] = [
            (FTS_D, 0, "dev.osmate", entry),
            (FTS_D, 1, "snapshots", entry),
            (FTS_D, 2, deleted.uuidString, entry),
            (FTS_DNR, 2, deleted.uuidString, nil),
            (FTS_D, 2, ".\(committed.uuidString).creating", entry),
            (FTS_DNR, 2, ".\(committed.uuidString).creating", nil),
            (FTS_D, 2, ".\(UUID().uuidString).creating", entry),
            (FTS_F, 3, "disk.img", disk),
            (FTS_DP, 2, "", nil),
            (FTS_D, 2, kept.uuidString, entry),
            (FTS_F, 3, "disk.img", disk),
            (FTS_DP, 2, kept.uuidString, nil),
            (FTS_DP, 1, "snapshots", nil),
            (FTS_F, 1, "disk.img", disk),
            (FTS_DP, 0, "dev.osmate", nil),
        ]
        for (info, level, name, usage) in walk {
            totals.add(info, level: level, name: name, usage: usage)
        }

        let added = walk.compactMap { $0.3 }.reduce(SpaceUsage(), +)
        #expect(totals.space == MachineSpace(bundle: added, snapshots: [SnapshotSpace(id: kept, usage: entry + disk)]))
    }

    @Test(.enabled(if: geteuid() != 0, "root reads any folder"))
    func anUnreadableFolderLeavesNoFigure() throws {
        try makeBundle()
        let snapshot = MachineBundle(url: folder).snapshot(UUID()).url
        let locked = snapshot.appending(path: "tpm", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 100).write(to: locked.appending(path: "state"))
        #expect(chmod(locked.path, 0) == 0)
        defer { chmod(locked.path, 0o755) }

        #expect(BundleSpace.measure(folder) == nil)
        #expect(BundleSpace.measureSnapshot(snapshot) == nil)
        #expect(BundleSpace.measureSnapshot(locked) == nil)
    }

    @Test func aMissingFolderHasNoSpace() {
        #expect(BundleSpace.measure(root.appending(path: "gone.osmate")) == nil)
        #expect(BundleSpace.measureSnapshot(root.appending(path: "gone")) == nil)
    }

    // ADR-0152: a disc's clone holds the person's file's blocks, which the bundle does not count.
    @Test func leavesTheDiscsFolderOut() throws {
        try makeBundle()
        let before = try #require(BundleSpace.measure(folder))
        let discs = folder.appending(path: "discs", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: discs, withIntermediateDirectories: true)
        let outside = root.appending(path: "person.iso")
        try Data(repeating: 1, count: 4 << 20).write(to: outside)
        #expect(copyfile(outside.path, discs.appending(path: "x.iso").path, nil, copyfile_flags_t(COPYFILE_CLONE)) == 0)
        let after = try #require(BundleSpace.measure(folder))
        #expect(after.bundle.allocated - before.bundle.allocated < 64 << 10, "the folder's own entry at most")
    }
}
