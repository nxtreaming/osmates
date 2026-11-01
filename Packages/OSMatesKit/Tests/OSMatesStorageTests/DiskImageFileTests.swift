import Darwin
import Foundation
import OSMatesApplication
import Synchronization
import Testing

@testable import OSMatesStorage

// What APFS's clones do with a file's data stream, which the canaries of ADR-0053 check without timing, in a folder on
// the tests' volume.
@Suite(.timeLimit(.minutes(1))) final class DiskImageFileTests {
    let folder: URL
    let copier = APFSDiskImageCopier()

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(
            path: "osmates-disk-image-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    static let mebibyte = 1 << 20

    // A file of `size` bytes with data only in `runs`, each a multiple of 4 KiB, written with their own pattern and
    // synced, and holes everywhere else.
    func sparseFile(_ name: String, size: Int, runs: [Range<Int>]) throws -> URL {
        let url = folder.appending(path: name)
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_TRUNC, 0o644)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        try #require(ftruncate(descriptor, off_t(size)) == 0)
        for (index, run) in runs.enumerated() {
            let bytes = (0..<run.count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ index &+ 1) }
            try #require(pwrite(descriptor, bytes, bytes.count, off_t(run.lowerBound)) == bytes.count)
        }
        try #require(fcntl(descriptor, F_FULLFSYNC) != -1)
        var start = 0
        for run in runs.sorted(by: { $0.lowerBound < $1.lowerBound }) + [size..<size] {
            if run.lowerBound > start {
                var hole = fpunchhole_t(
                    fp_flags: 0, reserved: 0, fp_offset: off_t(start), fp_length: off_t(run.lowerBound - start))
                try #require(fcntl(descriptor, F_PUNCHHOLE, &hole) == 0)
            }
            start = run.upperBound
        }
        return url
    }

    func file(_ name: String, _ contents: String) throws -> URL {
        let url = folder.appending(path: name)
        try Data(contents.utf8).write(to: url)
        return url
    }

    func text(_ url: URL) throws -> String {
        String(decoding: try Data(contentsOf: url), as: UTF8.self)
    }

    // MARK: - Clones

    @Test func clonesAndGivesTheCopyItsOwnData() throws {
        let image = try sparseFile("disk.img", size: 4 * Self.mebibyte, runs: [0..<(2 * Self.mebibyte)])
        let copy = folder.appending(path: "copy.img")
        let stream = try #require(try DiskImageFile.cloneID(of: image))

        _ = try copier.clone(image, to: copy)

        #expect(try DiskImageFile.cloneID(of: copy) != stream)
        #expect(try DiskImageFile.cloneID(of: image) == stream, "the source keeps its stream")
        #expect(try DiskImageFile.fullClones(of: image) == 1)
        #expect(try DiskImageFile.fullClones(of: copy) == 1)
        #expect(try Data(contentsOf: copy) == Data(contentsOf: image))
    }

    @Test func separatesAnImageThatSharesItsData() throws {
        let image = try sparseFile("disk.img", size: 4 * Self.mebibyte, runs: [0..<Self.mebibyte])
        let copy = folder.appending(path: "copy.img")
        try DiskImageFile.copy(image, to: copy)
        #expect(try DiskImageFile.fullClones(of: copy) == 2)
        #expect(try DiskImageFile.cloneID(of: copy) == DiskImageFile.cloneID(of: image))

        #expect(try copier.separate(copy) != nil)

        #expect(try DiskImageFile.fullClones(of: copy) == 1)
        #expect(try DiskImageFile.fullClones(of: image) == 1)
        #expect(try DiskImageFile.cloneID(of: copy) != DiskImageFile.cloneID(of: image))
        #expect(try Data(contentsOf: copy) == Data(contentsOf: image))
    }

    @Test func leavesAnImageWithItsOwnDataAlone() throws {
        let image = try sparseFile("disk.img", size: 4 * Self.mebibyte, runs: [0..<Self.mebibyte])
        let modified = try FileManager.default.attributesOfItem(atPath: image.path)[.modificationDate] as? Date

        #expect(try copier.separate(image) == nil)
        #expect(try FileManager.default.attributesOfItem(atPath: image.path)[.modificationDate] as? Date == modified)
    }

    // MARK: - Reverts

    @Test func replaceSwapsAndHandsBackTheOldImage() throws {
        let image = try file("disk.img", "running")
        let snapshot = try file("snapshot.img", "snapshot")
        var discarded: [String] = []

        try DiskImageFile.replace(image, withCopyOf: snapshot) { url in
            discarded.append(try text(url))
            try FileManager.default.removeItem(at: url)
        }

        #expect(try text(image) == "snapshot")
        #expect(discarded == ["running"])
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["disk.img", "snapshot.img"])
    }

    @Test func replaceRenamesWhenTheFileIsMissing() throws {
        let image = folder.appending(path: "nvram.bin")
        let snapshot = try file("snapshot.bin", "variables")
        var discarded: [URL] = []

        try DiskImageFile.replace(image, withCopyOf: snapshot) { discarded.append($0) }

        #expect(try text(image) == "variables")
        #expect(discarded.isEmpty)
    }

    // The swap is done once RENAME_SWAP returns; a trash that refuses the old image leaves it for the next start.
    @Test func keepsTheSwapWhenTheOldImageCannotBeDiscarded() throws {
        struct Refused: Error {}
        let image = try file("disk.img", "running")
        let snapshot = try file("snapshot.img", "snapshot")

        try DiskImageFile.replace(image, withCopyOf: snapshot) { _ in throw Refused() }

        #expect(try text(image) == "snapshot")
        #expect(try text(folder.appending(path: ".disk.img.incoming")) == "running")
    }

    @Test func handsBackALeftoverIncomingFile() throws {
        let image = try file("disk.img", "running")
        let leftover = try file(".disk.img.incoming", "stale")
        let snapshot = try file("snapshot.img", "snapshot")
        var discarded: [String] = []

        try DiskImageFile.replace(image, withCopyOf: snapshot) { url in
            #expect(url.lastPathComponent == leftover.lastPathComponent)
            discarded.append(try text(url))
            try FileManager.default.removeItem(at: url)
        }

        #expect(discarded == ["stale", "running"])
        #expect(try text(image) == "snapshot")
    }

    // MARK: - Pieces and compaction

    @Test func countsExtentsOfASparseFile() async throws {
        let pieces = (0..<16).map { $0 * 128 << 10..<($0 * 128 << 10) + (64 << 10) }
        let image = try sparseFile("disk.img", size: 4 * Self.mebibyte, runs: pieces)

        #expect(try await DiskImageFile.extents(of: image) >= pieces.count)
        let empty = try sparseFile("empty.img", size: 4 * Self.mebibyte, runs: [])
        #expect(try await DiskImageFile.extents(of: empty) == 0)
    }

    @Test func countsUnitsWithData() async throws {
        let mebibyte = Self.mebibyte
        let image = try sparseFile(
            "disk.img", size: 8 * mebibyte,
            runs: [
                0..<4096, 3 * mebibyte + (64 << 10)..<3 * mebibyte + (128 << 10),
                4 * mebibyte - 4096..<4 * mebibyte + 4096,
            ])

        let layout = try await DiskImageFile.layout(of: image)

        #expect(layout.compactedSize == UInt64(3 * mebibyte), "units 0, 3 and 4")
        #expect(layout.extents >= 3)
    }

    @Test func compactsWholeUnitsAndKeepsTheBytes() async throws {
        let mebibyte = Self.mebibyte
        let image = try sparseFile(
            "disk.img", size: 8 * mebibyte + 4096,
            runs: [
                0..<4096, 3 * mebibyte + (64 << 10)..<3 * mebibyte + (128 << 10), 8 * mebibyte..<8 * mebibyte + 4096,
            ])
        let compacted = folder.appending(path: "compacted.img")

        let written = try await DiskImageFile.compact(
            image, into: compacted, progress: { _ in }, isCancelled: { false })

        #expect(written == UInt64(2 * mebibyte + 4096), "two whole units and the last one, cut at the end")
        #expect(try Data(contentsOf: compacted) == Data(contentsOf: image))
        let attributes = try FileManager.default.attributesOfItem(atPath: compacted.path)
        #expect(attributes[.posixPermissions] as? Int == 0o644)
    }

    @Test func leavesUnitsWithoutDataAsHoles() async throws {
        let mebibyte = Self.mebibyte
        let image = try sparseFile(
            "disk.img", size: 8 * mebibyte, runs: [0..<4096, 5 * mebibyte..<5 * mebibyte + 4096])
        let compacted = folder.appending(path: "compacted.img")

        _ = try await DiskImageFile.compact(image, into: compacted, progress: { _ in }, isCancelled: { false })

        let descriptor = open(compacted.path, O_RDONLY)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        #expect(lseek(descriptor, 0, SEEK_DATA) == 0)
        #expect(lseek(descriptor, 0, SEEK_HOLE) == off_t(mebibyte), "the first unit is whole")
        #expect(lseek(descriptor, off_t(mebibyte), SEEK_DATA) == off_t(5 * mebibyte))
        #expect(lseek(descriptor, off_t(5 * mebibyte), SEEK_HOLE) == off_t(6 * mebibyte))
        #expect(lseek(descriptor, off_t(6 * mebibyte), SEEK_DATA) == -1)
    }

    // A gap under 16 MiB that APFS fills with zeros once the data is written back, here by a sync during the copy,
    // is a hole again once the run after it is written: the copy takes its data and about one gap at a time. The
    // file's end stays 16 MiB or more past each run, which APFS would fill too.
    @Test func keepsTheGapsHolesWhileItCopies() async throws {
        let mebibyte = Self.mebibyte
        let runs = (0..<8).map { $0 * 8 * mebibyte..<($0 * 8 + 1) * mebibyte }
        let image = try sparseFile("disk.img", size: 81 * mebibyte, runs: runs)
        let compacted = folder.appending(path: "compacted.img")
        let peak = Peak()

        _ = try await DiskImageFile.compact(
            image, into: compacted,
            progress: { written in
                let descriptor = open(compacted.path, O_RDONLY)
                guard descriptor >= 0 else { return }
                defer { close(descriptor) }
                var status = stat()
                guard fcntl(descriptor, F_FULLFSYNC) != -1, fstat(descriptor, &status) == 0 else { return }
                peak.record(UInt64(status.st_blocks) * 512, over: written)
            }, isCancelled: { false })

        #expect(peak.overData <= UInt64(8 * mebibyte), "at most one gap of 7 MiB over the data: \(peak.overData)")
        var status = stat()
        try #require(stat(compacted.path, &status) == 0)
        #expect(UInt64(status.st_blocks) * 512 == UInt64(8 * mebibyte))
    }

    @Test func stopsACompactionThatIsCancelled() async throws {
        let image = try sparseFile("disk.img", size: 4 * Self.mebibyte, runs: [0..<(2 * Self.mebibyte)])
        let compacted = folder.appending(path: "compacted.img")

        await #expect(throws: CancellationError.self) {
            try await DiskImageFile.compact(image, into: compacted, progress: { _ in }, isCancelled: { true })
        }
    }

    // MARK: - Handed files

    // ADR-0104: a copy the volume has no room for names the volume, or the folder when the volume's name is not read.
    @Test(arguments: [ENOSPC, EDQUOT])
    func aHandedCopyThatFillsItsVolumeNamesIt(_ code: Int32) throws {
        let source = try file("win.iso", "ISO")
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        let destination = folder.appending(path: "staged.iso")
        let full: HandedCopy.CopyData = { _, _, _ in code }

        let volume = try FileMachineStore.volume(holding: folder).name
        #expect(throws: VolumeFilled(volume: volume)) {
            try HandedCopy(size: 3, progress: { _, _ in }, copyData: full)
                .run(from: handle.fileDescriptor, name: "win.iso", to: destination)
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        let unnamed = HandedCopy(size: 3, progress: { _, _ in }, copyData: full, volumeName: { _ in nil })
        #expect(throws: VolumeFilled(volume: destination.deletingLastPathComponent().path)) {
            try unnamed.run(from: handle.fileDescriptor, name: "win.iso", to: destination)
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func aHandedCopyThatFailsOtherwiseCannotReadTheFile() throws {
        let source = try file("win.iso", "ISO")
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        let destination = folder.appending(path: "staged.iso")
        let copy = HandedCopy(size: 3, progress: { _, _ in }, copyData: { _, _, _ in EIO })

        #expect(throws: StorageError.handedFileUnreadable("win.iso", String(cString: strerror(EIO)))) {
            try copy.run(from: handle.fileDescriptor, name: "win.iso", to: destination)
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    // ADR-0104 point 11: one failed write ends the copy with its errno, whatever fcopyfile returns after QUIT, and
    // leaves nothing behind.
    @Test(arguments: [(ENOSPC, ENOSPC), (EDQUOT, EDQUOT), (ENOSPC, ECANCELED), (EIO, EIO)])
    func aHandedCopyStopsAtTheFirstFailedWrite(_ failure: Int32, _ returned: Int32) throws {
        let source = try file("win.iso", "ISO")
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        let destination = folder.appending(path: "staged.iso")
        let writes = CopyfileData(stage: COPYFILE_ERR, errno: failure, returning: returned)
        let copy = HandedCopy(size: 3, progress: { _, _ in }, copyData: writes.copyData)
        let started = ContinuousClock.now

        let thrown = #expect(throws: (any Error).self) {
            try copy.run(from: handle.fileDescriptor, name: "win.iso", to: destination)
        }
        #expect(ContinuousClock.now - started < .seconds(1))
        if failure == EIO {
            #expect(thrown as? StorageError == .handedFileUnreadable("win.iso", String(cString: strerror(EIO))))
        } else {
            let volume = try FileMachineStore.volume(holding: folder).name
            #expect(thrown as? VolumeFilled == VolumeFilled(volume: volume), "\(String(describing: thrown))")
        }
        #expect(writes.answers == [COPYFILE_QUIT])
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func aCancelledHandedCopyLeavesNothing() throws {
        let source = try file("win.iso", "ISO")
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        let destination = folder.appending(path: "staged.iso")
        let writes = CopyfileData(stage: COPYFILE_PROGRESS, errno: 0, returning: ECANCELED)
        let reported = Mutex<[UInt64]>([])
        let copy = HandedCopy(
            size: 3, progress: { copied, _ in reported.withLock { $0.append(copied) } }, copyData: writes.copyData)
        copy.cancel()

        try copy.run(from: handle.fileDescriptor, name: "win.iso", to: destination)

        #expect(writes.answers == [COPYFILE_QUIT])
        #expect(reported.withLock { $0 }.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    // An empty file's only progress comes after the copy's last cancel check, so this cancel is one the copy missed.
    @Test func aCancelAsTheCopyEndsLeavesNothing() async throws {
        let source = try file("empty.iso", "")
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        let descriptor = handle.fileDescriptor
        let destination = folder.appending(path: "staged.iso")
        let copying = Mutex<Task<Void, any Error>?>(nil)
        let (held, release) = AsyncStream<Void>.makeStream()
        let task = Task {
            for await _ in held { break }
            try await DiskImageFile.copy(descriptor, name: "empty.iso", to: destination) { _, _ in
                copying.withLock { $0?.cancel() }
            }
        }
        copying.withLock { $0 = task }
        release.yield()

        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }
}

// fcopyfile's data copy, which asks its callback as copyfile_data in Apple's copyfile.c does: after 2 bytes, at `stage`
// with errno set; CONTINUE writes again, SKIP ends without an error and anything else returns `returning`.
private final class CopyfileData: Sendable {
    let stage: Int32
    let failure: Int32
    let returning: Int32
    private let said = Mutex<[Int32]>([])

    init(stage: Int32, errno failure: Int32, returning: Int32) {
        self.stage = stage
        self.failure = failure
        self.returning = returning
    }

    var answers: [Int32] { said.withLock { $0 } }

    var copyData: HandedCopy.CopyData {
        { _, output, state in
            var callback: UnsafeRawPointer?
            var context: UnsafeMutableRawPointer?
            copyfile_state_get(state, UInt32(COPYFILE_STATE_STATUS_CB), &callback)
            copyfile_state_get(state, UInt32(COPYFILE_STATE_STATUS_CTX), &context)
            guard let callback else { return EINVAL }
            let status = unsafeBitCast(callback, to: copyfile_callback_t.self)
            let bytes: [UInt8] = [0x49, 0x53]
            _ = write(output, bytes, bytes.count)
            for _ in 0..<100 {
                errno = self.failure
                let answer = status(COPYFILE_COPY_DATA, self.stage, state, nil, nil, context)
                self.said.withLock { $0.append(answer) }
                switch answer {
                case COPYFILE_CONTINUE: continue
                case COPYFILE_SKIP: return 0
                default: return self.returning
                }
            }
            return ELOOP
        }
    }
}

// The most a copy took beyond the data it had written, from its queue.
final class Peak: Sendable {
    private let most = Mutex<UInt64>(0)

    func record(_ allocated: UInt64, over written: UInt64) {
        most.withLock { $0 = max($0, allocated - min(allocated, written)) }
    }

    var overData: UInt64 { most.withLock { $0 } }
}
