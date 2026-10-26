import CryptoKit
import Darwin
import Foundation
import OSMatesDomain

// A stopped machine's RAW disk grows; a macOS disk's recovery container moves to the new end (ADR-0088).
extension DiskImageFile {
    static let largestMove = 8 << 20

    // The new range is a hole, which takes no room until the guest writes it.
    static func grow(_ url: URL, to size: UInt64) throws {
        let descriptor = open(url.path, O_RDWR)
        guard descriptor >= 0 else { throw StorageError.writeFailed(url.path, String(cString: strerror(errno))) }
        defer { close(descriptor) }
        try grow(descriptor, path: url.path, to: size)
        try sync(descriptor, path: url.path)
    }

    // fsync where the file system has no F_FULLFSYNC, as the engine's disk does.
    static func sync(_ descriptor: Int32, path: String) throws {
        guard fcntl(descriptor, F_FULLFSYNC) == -1 else { return }
        guard errno == ENOTSUP || errno == ENOTTY else {
            throw StorageError.writeFailed(path, String(cString: strerror(errno)))
        }
        while fsync(descriptor) != 0 {
            guard errno == EINTR else { throw StorageError.writeFailed(path, String(cString: strerror(errno))) }
        }
    }

    private static func grow(_ descriptor: Int32, path: String, to size: UInt64) throws {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw StorageError.writeFailed(path, String(cString: strerror(errno)))
        }
        let current = UInt64(max(status.st_size, 0))
        guard size >= current else { throw StorageError.diskTooSmall(requested: size, image: current) }
        var result: Int32
        repeat {
            result = ftruncate(descriptor, off_t(size))
        } while result != 0 && errno == EINTR
        guard result == 0 else { throw StorageError.writeFailed(path, String(cString: strerror(errno))) }
    }

    static func partitionTable(of url: URL, diskSize: UInt64) throws -> GUIDPartitionTable {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { throw StorageError.readFailed(url.path, String(cString: strerror(errno))) }
        defer { close(descriptor) }
        return try partitionTable(descriptor, path: url.path, diskSize: diskSize)
    }

    fileprivate static func partitionTable(_ descriptor: Int32, path: String, diskSize: UInt64) throws
        -> GUIDPartitionTable
    {
        let head = try read(descriptor, path: path, at: 0, length: GUIDPartitionTable.headLength)
        do {
            let location = try GUIDPartitionTable.locate(head: head, diskSize: diskSize)
            let entries = try read(
                descriptor, path: path, at: location.entries.lowerBound, length: location.entries.count)
            return try GUIDPartitionTable.parse(head: head, entries: entries, diskSize: diskSize)
        } catch let error as GPTError {
            throw DiskLayoutProblem.table(error)
        }
    }

    static func allocated(in url: URL, range: Range<UInt64>) throws -> UInt64 {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { throw StorageError.readFailed(url.path, String(cString: strerror(errno))) }
        defer { close(descriptor) }
        return try dataRuns(descriptor, path: url.path, in: range).reduce(0) { $0 + UInt64($1.count) }
    }

    // Nothing of `disk` changes; the caller swaps the copy in.
    static func growMacOS(
        _ disk: URL, into growing: URL, _ plan: DiskGrowthPlan, _ layout: MacOSDiskGrowth,
        progress: @escaping @Sendable (Double) -> Void, isCancelled: @escaping @Sendable () -> Bool
    ) async throws {
        try await offThread {
            try cloneForcing(disk, to: growing)
            let descriptor = open(growing.path, O_RDWR)
            guard descriptor >= 0 else {
                throw StorageError.writeFailed(growing.path, String(cString: strerror(errno)))
            }
            defer { close(descriptor) }
            try grow(descriptor, path: growing.path, to: plan.size)
            let move = RecoveryContainerMove(descriptor: descriptor, path: growing.path)
            try move.run(layout, diskSize: plan.size, progress: progress, isCancelled: isCancelled)
        }
    }

    static func read(_ descriptor: Int32, path: String, at offset: UInt64, length: Int) throws -> Data {
        var data = Data(count: length)
        let count = data.withUnsafeMutableBytes { buffer in
            buffer.baseAddress.map { pread(descriptor, $0, length, off_t(offset)) } ?? 0
        }
        guard count == length else {
            if count < 0 { throw StorageError.readFailed(path, String(cString: strerror(errno))) }
            throw StorageError.shortCopy(path, expected: UInt64(length), copied: UInt64(max(count, 0)))
        }
        return data
    }

    static func dataRuns(_ descriptor: Int32, path: String, in range: Range<UInt64>) throws -> [Range<UInt64>] {
        var runs: [Range<UInt64>] = []
        try forEachDataRun(descriptor, path: path, in: off_t(range.lowerBound)..<off_t(range.upperBound)) {
            runs.append(UInt64($0)..<UInt64($1))
        }
        return runs
    }
}

// From the end backwards, as the ranges can overlap; it writes only ranges the plan computed inside the image.
private struct RecoveryContainerMove {
    let descriptor: Int32
    let path: String

    func run(_ layout: MacOSDiskGrowth, diskSize: UInt64, progress: (Double) -> Void, isCancelled: () -> Bool) throws {
        let read = try DiskImageFile.partitionTable(descriptor, path: path, diskSize: diskSize)
        guard read == layout.source else {
            throw StorageError.writeFailed(path, "its partition table changed since the growth was planned")
        }
        let blockSize = try fileSystemBlock()
        if let move = layout.move {
            let runs = try DiskImageFile.dataRuns(descriptor, path: path, in: move.from)
            let before = try digest(of: runs, base: move.from.lowerBound, at: move.from.lowerBound)
            try clear(layout.oldBackup, blockSize: blockSize)
            let total = runs.reduce(UInt64(0)) { $0 + UInt64($1.count) }
            var written: UInt64 = 0
            let shift = move.to.lowerBound - move.from.lowerBound
            try withUnsafeTemporaryAllocation(byteCount: DiskImageFile.largestMove, alignment: Int(getpagesize())) {
                guard let buffer = $0.baseAddress else { return }
                for run in runs.reversed() {
                    var end = run.upperBound
                    while end > run.lowerBound {
                        if isCancelled() { throw CancellationError() }
                        let length = Int(min(UInt64(DiskImageFile.largestMove), end - run.lowerBound))
                        let start = end - UInt64(length)
                        try copy(buffer, length: length, from: start, to: start + shift)
                        written += UInt64(length)
                        progress(total == 0 ? 1 : Double(written) / Double(total))
                        end = start
                    }
                }
            }
            // The old data left outside the copy, and inside it where the container had holes.
            let copied = runs.map { $0.lowerBound + shift..<$0.upperBound + shift }
            let stale = runs.flatMap { Self.subtract(copied, from: $0) }
            for range in stale {
                try clear(range, blockSize: blockSize)
            }
            try writeTable(layout.table, diskSize: diskSize)
            try sync()
            // Written back, APFS fills a gap under 16 MiB between writes with zeros (ADR-0053); the gaps are holes again.
            let gaps = Self.subtract(copied, from: move.to)
            for gap in gaps {
                try clear(gap, blockSize: blockSize)
            }
            try sync()
            let after = try digest(of: runs, base: move.from.lowerBound, at: move.to.lowerBound)
            guard after == before else {
                throw StorageError.writeFailed(path, "the recovery container's data differs after its move")
            }
            for gap in gaps {
                try checkZero(gap)
            }
        } else {
            try clear(layout.oldBackup, blockSize: blockSize)
            try writeTable(layout.table, diskSize: diskSize)
            try sync()
        }
        let reread = try DiskImageFile.partitionTable(descriptor, path: path, diskSize: diskSize)
        let backup = try backupTable(of: layout.table, diskSize: diskSize)
        guard reread.partitions == layout.table.partitions, reread.lastUsable == layout.table.lastUsable,
            backup == reread.entries
        else { throw StorageError.writeFailed(path, "its partition tables do not read back as written") }
    }

    private func writeTable(_ table: GUIDPartitionTable, diskSize: UInt64) throws {
        for write in table.encoded(diskSize: diskSize) {
            let count = write.bytes.withUnsafeBytes { buffer in
                buffer.baseAddress.map { pwrite(descriptor, $0, write.bytes.count, off_t(write.offset)) } ?? 0
            }
            guard count == write.bytes.count else {
                throw StorageError.writeFailed(path, String(cString: strerror(errno)))
            }
        }
    }

    // The backup header's array, once its header passes its checksum and names the primary's.
    private func backupTable(of table: GUIDPartitionTable, diskSize: UInt64) throws -> Data {
        let sectorSize = table.sectorSize
        let last = diskSize / sectorSize - 1
        let header = try DiskImageFile.read(descriptor, path: path, at: last * sectorSize, length: Int(sectorSize))
        let encoded = table.encoded(diskSize: diskSize)
        guard let written = encoded.last, written.offset == last * sectorSize, written.bytes == header else {
            throw StorageError.writeFailed(path, "its backup partition table does not read back as written")
        }
        let array = encoded[encoded.count - 2]
        return try DiskImageFile.read(descriptor, path: path, at: array.offset, length: array.bytes.count)
    }

    private func copy(_ buffer: UnsafeMutableRawPointer, length: Int, from source: UInt64, to destination: UInt64)
        throws
    {
        let read = pread(descriptor, buffer, length, off_t(source))
        guard read == length else {
            if read < 0 { throw StorageError.readFailed(path, String(cString: strerror(errno))) }
            throw StorageError.shortCopy(path, expected: UInt64(length), copied: UInt64(read))
        }
        guard pwrite(descriptor, buffer, length, off_t(destination)) == length else {
            throw StorageError.writeFailed(path, String(cString: strerror(errno)))
        }
    }

    // SHA-256 of each run's offset in the container, its length and its bytes, read from where the container starts.
    private func digest(of runs: [Range<UInt64>], base: UInt64, at start: UInt64) throws -> SHA256.Digest {
        var hash = SHA256()
        for run in runs {
            var field = [UInt8]()
            for value in [run.lowerBound - base, UInt64(run.count)] {
                field += (0..<8).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
            }
            hash.update(data: field)
            var offset = run.lowerBound
            while offset < run.upperBound {
                let length = Int(min(UInt64(DiskImageFile.largestMove), run.upperBound - offset))
                hash.update(
                    data: try DiskImageFile.read(descriptor, path: path, at: offset - base + start, length: length))
                offset += UInt64(length)
            }
        }
        return hash.finalize()
    }

    // A hole where the blocks allow, zeros at its edges.
    private func clear(_ range: Range<UInt64>, blockSize: UInt64) throws {
        for run in try DiskImageFile.dataRuns(descriptor, path: path, in: range) {
            let start = (run.lowerBound + blockSize - 1) / blockSize * blockSize
            let end = run.upperBound / blockSize * blockSize
            if start < end {
                var hole = fpunchhole_t(
                    fp_flags: 0, reserved: 0, fp_offset: off_t(start), fp_length: off_t(end - start))
                guard fcntl(descriptor, F_PUNCHHOLE, &hole) == 0 else {
                    throw StorageError.writeFailed(path, String(cString: strerror(errno)))
                }
                try zero(run.lowerBound..<start)
                try zero(end..<run.upperBound)
            } else {
                try zero(run)
            }
        }
    }

    private func zero(_ range: Range<UInt64>) throws {
        guard !range.isEmpty else { return }
        let zeros = [UInt8](repeating: 0, count: Int(range.count))
        guard pwrite(descriptor, zeros, zeros.count, off_t(range.lowerBound)) == zeros.count else {
            throw StorageError.writeFailed(path, String(cString: strerror(errno)))
        }
    }

    private func checkZero(_ range: Range<UInt64>) throws {
        for run in try DiskImageFile.dataRuns(descriptor, path: path, in: range) {
            var offset = run.lowerBound
            while offset < run.upperBound {
                let length = Int(min(UInt64(DiskImageFile.largestMove), run.upperBound - offset))
                let data = try DiskImageFile.read(descriptor, path: path, at: offset, length: length)
                guard data.allSatisfy({ $0 == 0 }) else {
                    throw StorageError.writeFailed(path, "the recovery container's holes hold data after its move")
                }
                offset += UInt64(length)
            }
        }
    }

    private func fileSystemBlock() throws -> UInt64 {
        var status = statfs()
        guard fstatfs(descriptor, &status) == 0 else {
            throw StorageError.readFailed(path, String(cString: strerror(errno)))
        }
        return UInt64(max(status.f_bsize, 512))
    }

    private func sync() throws {
        try DiskImageFile.sync(descriptor, path: path)
    }

    // `range` without the sorted, disjoint `ranges`.
    static func subtract(_ ranges: [Range<UInt64>], from range: Range<UInt64>) -> [Range<UInt64>] {
        var left: [Range<UInt64>] = []
        var position = range.lowerBound
        for cut in ranges where cut.upperBound > position && cut.lowerBound < range.upperBound {
            if cut.lowerBound > position {
                left.append(position..<cut.lowerBound)
            }
            position = max(position, cut.upperBound)
        }
        if position < range.upperBound {
            left.append(position..<range.upperBound)
        }
        return left
    }
}
