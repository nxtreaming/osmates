import CryptoKit
import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain

// A machine's bundle copied onto another volume for a move (ADR-0159). clonefile(2) works within one volume only, so
// each file's data runs are read and written, the gaps between them punched as a compaction does; once synced, the
// copy is read back past the cache and compared with the source by SHA-256 before it counts.
struct BundleCopy {
    enum Kind {
        case folder
        case file(runs: [Range<off_t>], size: off_t)
        case link
    }

    struct Item {
        var source: URL
        var destination: URL
        var kind: Kind
    }

    let items: [Item]
    let total: UInt64

    // What reclaim takes up, and a running machine's disc clones, stay behind (ADR-0124 point 8, ADR-0152).
    static func leavesBehind(_ name: String) -> Bool {
        if name == MachineBundle(url: URL(filePath: "/")).discs.lastPathComponent { return true }
        guard name.hasPrefix(".") else { return false }
        let leftovers = ["incoming", "compacting", "growing", "creating", "saving"]
        return leftovers.contains((name as NSString).pathExtension) || name.hasPrefix(".export-")
    }

    // Every folder, file and link of the bundle but what it leaves behind, each file's data runs read once.
    init(_ bundle: URL, into destination: URL) throws {
        try self.init(item: bundle, into: destination, leavingBehind: Self.leavesBehind)
    }

    // A folder with what it holds but the names at its top `leavingBehind` gives, or one file: an image cache's entry or
    // partial download (ADR-0068).
    init(item: URL, into destination: URL, leavingBehind: (String) -> Bool = { _ in false }) throws {
        var status = stat()
        guard lstat(item.path, &status) == 0 else {
            throw StorageError.readFailed(item.path, String(cString: strerror(errno)))
        }
        if status.st_mode & S_IFMT == S_IFREG {
            let runs = try Self.runs(of: item)
            self.items = [Item(source: item, destination: destination, kind: .file(runs: runs, size: status.st_size))]
            self.total = runs.reduce(0) { $0 + UInt64($1.count) }
            return
        }
        var items = [Item(source: item, destination: destination, kind: .folder)]
        var total: UInt64 = 0
        func walk(_ folder: URL, _ copy: URL, top: Bool) throws {
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
            for name in names where !(top && leavingBehind(name)) {
                let source = folder.appending(path: name)
                let target = copy.appending(path: name)
                var status = stat()
                guard lstat(source.path, &status) == 0 else {
                    throw StorageError.readFailed(source.path, String(cString: strerror(errno)))
                }
                switch status.st_mode & S_IFMT {
                case S_IFDIR:
                    items.append(Item(source: source, destination: target, kind: .folder))
                    try walk(source, target, top: false)
                case S_IFREG:
                    let runs = try Self.runs(of: source)
                    total += runs.reduce(0) { $0 + UInt64($1.count) }
                    items.append(
                        Item(source: source, destination: target, kind: .file(runs: runs, size: status.st_size)))
                case S_IFLNK:
                    items.append(Item(source: source, destination: target, kind: .link))
                default:
                    continue
                }
            }
        }
        try walk(item, destination, top: true)
        self.items = items
        self.total = total
    }

    private static func runs(of file: URL) throws -> [Range<off_t>] {
        let descriptor = open(file.path, O_RDONLY)
        guard descriptor >= 0 else { throw StorageError.readFailed(file.path, String(cString: strerror(errno))) }
        defer { close(descriptor) }
        var runs: [Range<off_t>] = []
        try DiskImageFile.forEachDataRun(descriptor, path: file.path) { data, hole in
            runs.append(data..<hole)
        }
        return runs
    }

    static let chunk = 8 << 20

    // Folders first, then each file's data, synced, then read back; metadata last, folders after what they hold.
    func run(
        volume: String, progress: (MoveProgress) -> Void, isCancelled: () -> Bool
    ) throws {
        var report = MoveProgress(total: total)
        var digests: [URL: SHA256.Digest] = [:]
        try withUnsafeTemporaryAllocation(byteCount: Self.chunk, alignment: Int(getpagesize())) { raw in
            guard let buffer = raw.baseAddress else { return }
            for item in items {
                if isCancelled() { throw CancellationError() }
                switch item.kind {
                case .folder:
                    guard mkdir(item.destination.path, 0o755) == 0 else {
                        throw Self.writeError(item.destination, volume: volume)
                    }
                case .link:
                    let target = try FileManager.default.destinationOfSymbolicLink(atPath: item.source.path)
                    guard symlink(target, item.destination.path) == 0 else {
                        throw Self.writeError(item.destination, volume: volume)
                    }
                case .file(let runs, let size):
                    digests[item.source] = try copy(
                        item, runs: runs, size: size, buffer: buffer, volume: volume, isCancelled: isCancelled
                    ) { written in
                        report.copied += written
                        progress(report)
                    }
                }
            }
            for item in items {
                guard case .file(let runs, _) = item.kind else { continue }
                if isCancelled() { throw CancellationError() }
                let digest = try Self.digest(of: item.destination, runs: runs, buffer: buffer, isCancelled: isCancelled)
                {
                    read in
                    report.checked += read
                    progress(report)
                }
                guard digest == digests[item.source] else {
                    throw StorageError.diskCopyFailed(
                        item.destination.path, "the copy read back differs from \(item.source.lastPathComponent)")
                }
            }
        }
        for item in items.reversed() {
            let flags = copyfile_flags_t(COPYFILE_STAT | COPYFILE_XATTR | COPYFILE_ACL | COPYFILE_NOFOLLOW)
            guard copyfile(item.source.path, item.destination.path, nil, flags) == 0 else {
                throw Self.writeError(item.destination, volume: volume)
            }
        }
    }

    // Each run is read and written in order, hashed with its offset; a gap is punched once the run after it is written,
    // as APFS fills a gap under 16 MiB with zeros otherwise (ADR-0053).
    private func copy(
        _ item: Item, runs: [Range<off_t>], size: off_t, buffer: UnsafeMutableRawPointer, volume: String,
        isCancelled: () -> Bool, written: (UInt64) -> Void
    ) throws -> SHA256.Digest {
        let input = open(item.source.path, O_RDONLY)
        guard input >= 0 else { throw StorageError.readFailed(item.source.path, String(cString: strerror(errno))) }
        defer { close(input) }
        let output = open(item.destination.path, O_RDWR | O_CREAT | O_EXCL, 0o644)
        guard output >= 0 else { throw Self.writeError(item.destination, volume: volume) }
        defer { close(output) }
        _ = fcntl(input, F_NOCACHE, 1)
        _ = fcntl(output, F_NOCACHE, 1)
        guard ftruncate(output, size) == 0 else { throw Self.writeError(item.destination, volume: volume) }
        var status = stat()
        let block = off_t(fstat(output, &status) == 0 ? max(status.st_blksize, 4096) : 4096)
        func punch(_ gap: Range<off_t>) throws {
            let start = (gap.lowerBound + block - 1) / block * block
            let end = gap.upperBound / block * block
            guard end > start else { return }
            var hole = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: start, fp_length: end - start)
            guard fcntl(output, F_PUNCHHOLE, &hole) == 0 else {
                throw Self.writeError(item.destination, volume: volume)
            }
        }
        var hasher = SHA256()
        var copiedTo: off_t = 0
        for run in runs {
            var position = run.lowerBound
            while position < run.upperBound {
                if isCancelled() { throw CancellationError() }
                let length = Int(min(off_t(Self.chunk), run.upperBound - position))
                let read = pread(input, buffer, length, position)
                guard read == length else {
                    if read < 0 { throw StorageError.readFailed(item.source.path, String(cString: strerror(errno))) }
                    throw StorageError.shortCopy(
                        item.source.path, expected: UInt64(run.upperBound), copied: UInt64(position) + UInt64(read))
                }
                Self.hash(&hasher, offset: position, bytes: UnsafeRawBufferPointer(start: buffer, count: length))
                guard pwrite(output, buffer, length, position) == length else {
                    throw Self.writeError(item.destination, volume: volume)
                }
                position += off_t(length)
                written(UInt64(length))
            }
            try punch(copiedTo..<run.lowerBound)
            copiedTo = run.upperBound
        }
        try punch(copiedTo..<size)
        guard fcntl(output, F_FULLFSYNC) != -1 else { throw Self.writeError(item.destination, volume: volume) }
        return hasher.finalize()
    }

    private static func digest(
        of file: URL, runs: [Range<off_t>], buffer: UnsafeMutableRawPointer, isCancelled: () -> Bool,
        read: (UInt64) -> Void
    ) throws -> SHA256.Digest {
        let input = open(file.path, O_RDONLY)
        guard input >= 0 else { throw StorageError.readFailed(file.path, String(cString: strerror(errno))) }
        defer { close(input) }
        _ = fcntl(input, F_NOCACHE, 1)
        var hasher = SHA256()
        for run in runs {
            var position = run.lowerBound
            while position < run.upperBound {
                if isCancelled() { throw CancellationError() }
                let length = Int(min(off_t(chunk), run.upperBound - position))
                guard pread(input, buffer, length, position) == length else {
                    throw StorageError.readFailed(file.path, String(cString: strerror(errno)))
                }
                hash(&hasher, offset: position, bytes: UnsafeRawBufferPointer(start: buffer, count: length))
                position += off_t(length)
                read(UInt64(length))
            }
        }
        return hasher.finalize()
    }

    private static func hash(_ hasher: inout SHA256, offset: off_t, bytes: UnsafeRawBufferPointer) {
        withUnsafeBytes(of: offset.littleEndian) { hasher.update(bufferPointer: $0) }
        hasher.update(bufferPointer: bytes)
    }

    private static func writeError(_ url: URL, volume: String) -> any Error {
        let code = errno
        if code == ENOSPC || code == EDQUOT { return VolumeFilled(volume: volume) }
        return StorageError.writeFailed(url.path, String(cString: strerror(code)))
    }
}
