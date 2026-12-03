import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization
import os

enum DiskImageFile {
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "storage")

    static func copy(_ source: URL, to destination: URL) throws {
        guard copyfile(source.path, destination.path, nil, copyfile_flags_t(COPYFILE_CLONE)) == 0 else {
            throw StorageError.diskCopyFailed(source.path, String(cString: strerror(errno)))
        }
    }

    // `file` is never half replaced; what it held, and a copy an earlier replace left, go to `discard` (ADR-0053).
    static func replace(_ file: URL, withCopyOf source: URL, discard: (URL) throws -> Void) throws {
        let incoming = file.deletingLastPathComponent().appending(path: ".\(file.lastPathComponent).incoming")
        if exists(incoming) {
            try discard(incoming)
        }
        try copy(source, to: incoming)
        let swapped: Bool
        do {
            swapped = try swap(incoming, with: file)
        } catch {
            try? FileManager.default.removeItem(at: incoming)
            throw error
        }
        guard swapped else { return }
        do {
            try discard(incoming)
        } catch {
            // `file` is replaced already; the next replace or osmatesd's next start takes the old one up.
            logger.error(
                "Leaving \(incoming.path, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    // True when the old `file` is at `incoming`'s path now; a missing file or no RENAME_SWAP gets a rename.
    @discardableResult
    static func swap(_ incoming: URL, with file: URL) throws -> Bool {
        if renamex_np(incoming.path, file.path, UInt32(RENAME_SWAP)) == 0 { return true }
        var error = errno
        if error == ENOENT || error == ENOTSUP {
            if rename(incoming.path, file.path) == 0 { return false }
            error = errno
        }
        throw StorageError.diskCopyFailed(file.path, String(cString: strerror(error)))
    }

    static func exists(_ url: URL) -> Bool {
        var status = stat()
        return lstat(url.path, &status) == 0
    }

    // An empty disk: a sparse file, which takes no room until the guest writes to it.
    static func create(_ url: URL, size: UInt64) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil), truncate(url.path, off_t(size)) == 0
        else {
            throw StorageError.writeFailed(url.path, String(cString: strerror(errno)))
        }
    }

    // A copy keeps the image's holes where the cache is on another volume than the machine's library (ADR-0159).
    static func clone(_ source: URL, to destination: URL, size: UInt64) throws {
        let flags = copyfile_flags_t(COPYFILE_CLONE | COPYFILE_DATA_SPARSE)
        guard copyfile(source.path, destination.path, nil, flags) == 0 else {
            throw StorageError.diskCopyFailed(source.path, String(cString: strerror(errno)))
        }
        // The source in the image cache is read-only.
        guard chmod(destination.path, 0o644) == 0 else {
            throw StorageError.diskCopyFailed(destination.path, String(cString: strerror(errno)))
        }
        let current = try FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? UInt64 ?? 0
        guard size >= current else { throw StorageError.diskTooSmall(requested: size, image: current) }
        // Growing a file leaves a hole: the new space takes no room until the guest writes to it.
        guard truncate(destination.path, off_t(size)) == 0 else {
            throw StorageError.diskCopyFailed(destination.path, String(cString: strerror(errno)))
        }
    }
}

// Clones share a data stream until one is written, which then takes a stream of its own, slowly (ADR-0053).
extension DiskImageFile {
    static let unit: UInt64 = 1 << 20
    static let largestCompactionWrite = 8 << 20

    static func cloneForcing(_ source: URL, to destination: URL) throws {
        guard copyfile(source.path, destination.path, nil, copyfile_flags_t(COPYFILE_CLONE_FORCE)) == 0 else {
            let error = errno
            if error == ENOTSUP || error == EXDEV { throw StorageError.cannotClone(source.path) }
            throw StorageError.diskCopyFailed(source.path, String(cString: strerror(error)))
        }
    }

    // The write returns once the file has a data stream of its own; a sync would add nothing.
    static func split(_ url: URL) throws {
        let descriptor = open(url.path, O_RDWR)
        guard descriptor >= 0 else { throw StorageError.writeFailed(url.path, String(cString: strerror(errno))) }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw StorageError.writeFailed(url.path, String(cString: strerror(errno)))
        }
        let length = min(4096, Int(max(status.st_size, 0)))
        guard length > 0 else { return }
        try withUnsafeTemporaryAllocation(byteCount: length, alignment: 16) { buffer in
            guard let start = buffer.baseAddress, pread(descriptor, start, length, 0) == length,
                pwrite(descriptor, start, length, 0) == length
            else { throw StorageError.writeFailed(url.path, String(cString: strerror(errno))) }
        }
    }

    // Itself counted; 1 on a volume that does not keep the count.
    static func fullClones(of url: URL) throws -> Int {
        Int(try cloneAttributes(of: url).fullClones ?? 1)
    }

    static func cloneID(of url: URL) throws -> UInt64? {
        try cloneAttributes(of: url).cloneID
    }

    // getattrlist(2) packs the length and the returned set, then each requested attribute, defaults for invalid ones.
    private static func cloneAttributes(of url: URL) throws -> (cloneID: UInt64?, fullClones: UInt32?) {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        request.forkattr = attrgroup_t(ATTR_CMNEXT_CLONEID | ATTR_CMNEXT_CLONE_REFCNT)
        let returnedOffset = MemoryLayout<UInt32>.size
        let cloneIDOffset = returnedOffset + MemoryLayout<attribute_set_t>.size
        let countOffset = cloneIDOffset + MemoryLayout<UInt64>.size
        let size = countOffset + MemoryLayout<UInt32>.size
        let options = UInt32(FSOPT_ATTR_CMN_EXTENDED | FSOPT_PACK_INVAL_ATTRS | FSOPT_NOFOLLOW)
        return try withUnsafeTemporaryAllocation(byteCount: size, alignment: 8) { buffer in
            guard let start = buffer.baseAddress, getattrlist(url.path, &request, start, size, options) == 0 else {
                throw StorageError.diskCopyFailed(url.path, String(cString: strerror(errno)))
            }
            let returned = start.loadUnaligned(fromByteOffset: returnedOffset, as: attribute_set_t.self).forkattr
            let cloneID = start.loadUnaligned(fromByteOffset: cloneIDOffset, as: UInt64.self)
            let count = start.loadUnaligned(fromByteOffset: countOffset, as: UInt32.self)
            return (
                returned & attrgroup_t(ATTR_CMNEXT_CLONEID) != 0 ? cloneID : nil,
                returned & attrgroup_t(ATTR_CMNEXT_CLONE_REFCNT) != 0 ? count : nil
            )
        }
    }

    static func extents(of url: URL) async throws -> Int {
        try await layout(of: url).extents
    }

    // The extents of each data run, and the units the runs touch, in one pass over the file's runs.
    static func layout(of url: URL) async throws -> DiskLayout {
        try await offThread {
            let descriptor = open(url.path, O_RDONLY)
            guard descriptor >= 0 else {
                throw StorageError.diskCopyFailed(url.path, String(cString: strerror(errno)))
            }
            defer { close(descriptor) }
            var extents = 0
            var units: UInt64 = 0
            var unitsTo: off_t = 0
            let unit = off_t(self.unit)
            try forEachDataRun(descriptor, path: url.path) { data, hole in
                let start = max(data / unit * unit, unitsTo)
                unitsTo = (hole + unit - 1) / unit * unit
                units += UInt64(max(unitsTo - start, 0) / unit)
                var position = data
                while position < hole {
                    var map = log2phys()
                    map.l2p_contigbytes = hole - position
                    map.l2p_devoffset = position
                    guard fcntl(descriptor, F_LOG2PHYS_EXT, &map) != -1 else {
                        throw StorageError.diskCopyFailed(url.path, String(cString: strerror(errno)))
                    }
                    extents += 1
                    // Data not yet on the device maps to nothing; the rest of the run counts as one piece.
                    guard map.l2p_contigbytes > 0 else { break }
                    position += map.l2p_contigbytes
                }
            }
            return DiskLayout(extents: extents, compactedSize: units * self.unit)
        }
    }

    // Whole units in order, so the copy lies in as few pieces as the free space allows; holes in a unit become zeros.
    static func compact(
        _ source: URL, into destination: URL, progress: @escaping @Sendable (UInt64) -> Void,
        isCancelled: @escaping @Sendable () -> Bool
    ) async throws -> UInt64 {
        try await offThread {
            try copyUnits(of: source, into: destination, progress: progress, isCancelled: isCancelled)
        }
    }

    private static func copyUnits(
        of source: URL, into destination: URL, progress: (UInt64) -> Void, isCancelled: () -> Bool
    ) throws -> UInt64 {
        let input = open(source.path, O_RDONLY)
        guard input >= 0 else { throw StorageError.diskCopyFailed(source.path, String(cString: strerror(errno))) }
        defer { close(input) }
        let output = open(destination.path, O_RDWR | O_CREAT | O_EXCL, 0o644)
        guard output >= 0 else {
            throw StorageError.writeFailed(destination.path, String(cString: strerror(errno)))
        }
        defer { close(output) }
        var status = stat()
        guard fstat(input, &status) == 0, ftruncate(output, status.st_size) == 0 else {
            throw StorageError.writeFailed(destination.path, String(cString: strerror(errno)))
        }
        var written: UInt64 = 0
        var copiedTo: off_t = 0
        // Once the data is written back, on a sync or by itself within about 30 seconds, APFS fills with zeros a gap
        // under 16 MiB between writes, and a file's end under 16 MiB after its last write. A gap punched once the run
        // after it is written stays a hole, so the copy takes its data and about one gap at a time.
        func punch(_ gap: Range<off_t>) throws {
            guard !gap.isEmpty else { return }
            var hole = fpunchhole_t(
                fp_flags: 0, reserved: 0, fp_offset: gap.lowerBound, fp_length: gap.upperBound - gap.lowerBound)
            guard fcntl(output, F_PUNCHHOLE, &hole) == 0 else {
                throw StorageError.writeFailed(destination.path, String(cString: strerror(errno)))
            }
        }
        try withUnsafeTemporaryAllocation(byteCount: largestCompactionWrite, alignment: Int(getpagesize())) {
            guard let buffer = $0.baseAddress else { return }
            try forEachUnitRun(input, path: source.path) { start, end in
                var position = start
                while position < end {
                    if isCancelled() { throw CancellationError() }
                    let length = Int(min(off_t(largestCompactionWrite), end - position))
                    let read = pread(input, buffer, length, position)
                    guard read == length else {
                        if read < 0 { throw StorageError.diskCopyFailed(source.path, String(cString: strerror(errno))) }
                        throw StorageError.shortCopy(
                            source.path, expected: UInt64(status.st_size), copied: UInt64(position) + UInt64(read))
                    }
                    guard pwrite(output, buffer, length, position) == length else {
                        throw StorageError.writeFailed(destination.path, String(cString: strerror(errno)))
                    }
                    position += off_t(length)
                    written += UInt64(length)
                    progress(written)
                }
                try punch(copiedTo..<start)
                copiedTo = end
            }
        }
        let blockSize = off_t(max(status.st_blksize, 4096))
        try punch(copiedTo..<max(copiedTo, status.st_size / blockSize * blockSize))
        guard fcntl(output, F_FULLFSYNC) != -1 else {
            throw StorageError.writeFailed(destination.path, String(cString: strerror(errno)))
        }
        return written
    }

    // The data runs that meet `range`, cut to it; the whole file's without one.
    static func forEachDataRun(
        _ descriptor: Int32, path: String, in range: Range<off_t>? = nil, _ body: (off_t, off_t) throws -> Void
    ) throws {
        var position = range?.lowerBound ?? 0
        let end = range?.upperBound ?? .max
        while position < end {
            let data = lseek(descriptor, position, SEEK_DATA)
            guard data >= 0 else {
                if errno == ENXIO { return }
                throw StorageError.readFailed(path, String(cString: strerror(errno)))
            }
            guard data < end else { return }
            let hole = lseek(descriptor, data, SEEK_HOLE)
            guard hole > data else { throw StorageError.readFailed(path, String(cString: strerror(errno))) }
            try body(data, min(hole, end))
            position = hole
        }
    }

    // The last unit is cut at the file's end.
    private static func forEachUnitRun(_ descriptor: Int32, path: String, _ body: (off_t, off_t) throws -> Void)
        throws
    {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw StorageError.diskCopyFailed(path, String(cString: strerror(errno)))
        }
        let unit = off_t(self.unit)
        var copiedTo: off_t = 0
        try forEachDataRun(descriptor, path: path) { data, hole in
            let start = max(data / unit * unit, copiedTo)
            let end = min((hole + unit - 1) / unit * unit, status.st_size)
            guard end > start else { return }
            try body(start, end)
            copiedTo = end
        }
    }

    // As copy(_:name:to:progress:) does: never .main, never the cooperative pool.
    static func offThread<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws
        -> Value
    {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(with: Result { try work() }) }
        }
    }
}

// A file a client handed over as a descriptor, which osmatesd has no path to (ADR-0047).
extension DiskImageFile {
    static func status(of descriptor: Int32, name: String) throws -> stat {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw StorageError.handedFileUnreadable(name, String(cString: strerror(errno)))
        }
        guard status.st_mode & S_IFMT == S_IFREG else {
            throw StorageError.handedFileUnreadable(name, "it is not a regular file")
        }
        return status
    }

    // The descriptor shares its offset with the client's, and fcopyfile copies from that offset, so the copy starts
    // from 0 and is checked against the file's size.
    static func copy(
        _ descriptor: Int32, name: String, to destination: URL,
        progress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws {
        let size = UInt64(max(try status(of: descriptor, name: name).st_size, 0))
        let copy = HandedCopy(size: size, progress: progress)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(
                        with: Result { try copy.run(from: descriptor, name: name, to: destination) })
                }
            }
        } onCancel: {
            copy.cancel()
        }
        if copy.isCancelled {
            try? FileManager.default.removeItem(at: destination)
            throw CancellationError()
        }
    }
}

// One copy's state, which fcopyfile's callback reaches through its context pointer.
final class HandedCopy: Sendable {
    // fcopyfile from the first descriptor to the second: 0, or its errno.
    typealias CopyData = @Sendable (Int32, Int32, copyfile_state_t) -> Int32

    let size: UInt64
    let progress: @Sendable (UInt64, UInt64) -> Void
    private let copyData: CopyData
    private let volumeName: @Sendable (URL) -> String?
    private let cancelled = Atomic<Bool>(false)
    private let failedWrite = Atomic<Int32>(0)

    init(
        size: UInt64, progress: @escaping @Sendable (UInt64, UInt64) -> Void,
        copyData: @escaping CopyData = { fcopyfile($0, $1, $2, copyfile_flags_t(COPYFILE_DATA)) == 0 ? 0 : errno },
        volumeName: @escaping @Sendable (URL) -> String? = { try? FileMachineStore.volume(holding: $0).name }
    ) {
        self.size = size
        self.progress = progress
        self.copyData = copyData
        self.volumeName = volumeName
    }

    var isCancelled: Bool { cancelled.load(ordering: .relaxed) }

    func cancel() {
        cancelled.store(true, ordering: .relaxed)
    }

    func run(from descriptor: Int32, name: String, to destination: URL) throws {
        guard lseek(descriptor, 0, SEEK_SET) == 0 else {
            throw StorageError.handedFileUnreadable(name, String(cString: strerror(errno)))
        }
        let output = open(destination.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard output >= 0 else { throw StorageError.writeFailed(destination.path, String(cString: strerror(errno))) }
        var finished = false
        defer {
            close(output)
            if !finished { unlink(destination.path) }
        }
        guard let state = copyfile_state_alloc() else {
            throw StorageError.writeFailed(destination.path, "cannot set up the copy")
        }
        defer { copyfile_state_free(state) }
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: copyfile_callback_t = { what, stage, state, _, _, context in
            guard let context else { return COPYFILE_CONTINUE }
            let copy = Unmanaged<HandedCopy>.fromOpaque(context).takeUnretainedValue()
            if copy.isCancelled { return COPYFILE_QUIT }
            // CONTINUE writes the same bytes again, forever on a full volume (copyfile(3)).
            if stage == COPYFILE_ERR {
                copy.failedWrite.store(errno, ordering: .relaxed)
                return COPYFILE_QUIT
            }
            if what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS {
                var copied: off_t = 0
                copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
                copy.progress(UInt64(max(copied, 0)), copy.size)
            }
            return COPYFILE_CONTINUE
        }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self))
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), context)
        let code = withExtendedLifetime(self) { copyData(descriptor, output, state) }
        if isCancelled { return }
        guard code == 0 else {
            let failed = failedWrite.load(ordering: .relaxed)
            let cause = failed != 0 ? failed : code
            if cause == ENOSPC || cause == EDQUOT {
                let folder = destination.deletingLastPathComponent()
                throw VolumeFilled(volume: volumeName(folder) ?? folder.path)
            }
            throw StorageError.handedFileUnreadable(name, String(cString: strerror(cause)))
        }
        var written = stat()
        guard fstat(output, &written) == 0, UInt64(max(written.st_size, 0)) == size else {
            throw StorageError.shortCopy(name, expected: size, copied: UInt64(max(written.st_size, 0)))
        }
        finished = true
        progress(size, size)
    }
}
