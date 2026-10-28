import Darwin
import Foundation
import OSMatesDomain
import Synchronization

// Writes a disk image so that zeros take no space. It writes only the blocks that hold data, and when it finishes it
// punches holes everywhere else: APFS keeps a gap between two writes as a hole only when the gap is large, and
// otherwise fills it with zeros on disk.
final class SparseFileWriter {
    static let blockSize = 64 * 1024
    // The unit holes are punched in: APFS's block size.
    static let holeAlignment: UInt64 = 4096

    private let descriptor: Int32
    let url: URL
    // The ranges written, merged when they touch, in write order.
    private var dataRanges: [Range<UInt64>] = []

    private let stop: StopSignal?
    // The bytes the disk may take on the volume, and those its writes took so far.
    private let limit: UInt64?
    private(set) var written: UInt64 = 0

    // No machine's disk is larger, so no untrusted image writes past it (ADR-0090).
    static let largestDisk = MachineConfiguration.maximumDiskSize

    init(creating url: URL, stop: StopSignal? = nil, limit: UInt64? = nil) throws {
        descriptor = open(url.path, O_RDWR | O_CREAT | O_TRUNC, 0o644)
        guard descriptor >= 0 else { throw ImageError.writeFailed(url.path, String(cString: strerror(errno))) }
        self.url = url
        self.stop = stop
        self.limit = limit
    }

    deinit {
        close(descriptor)
    }

    // Writes `data` at `offset`, skipping the blocks of it that are all zeros.
    func write(_ data: Data, at offset: UInt64) throws {
        if stop?.isRaised == true { throw CancellationError() }
        let (end, overflow) = offset.addingReportingOverflow(UInt64(data.count))
        guard !overflow, end <= Self.largestDisk else { throw ImageError.unsupportedImage(.tooLarge(end)) }
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var start = 0
            while start < bytes.count {
                // Blocks are aligned to the file, so that skipped blocks line up with file-system blocks.
                let blockEnd = (Int((offset + UInt64(start)) / UInt64(Self.blockSize)) + 1) * Self.blockSize
                let end = min(bytes.count, blockEnd - Int(offset))
                let block = UnsafeRawBufferPointer(rebasing: bytes[start..<end])
                if !block.allSatisfy({ $0 == 0 }) {
                    try write(block, at: offset + UInt64(start))
                }
                start = end
            }
        }
    }

    private func write(_ block: UnsafeRawBufferPointer, at position: UInt64) throws {
        guard let base = block.baseAddress else { return }
        if let limit, self.written + UInt64(block.count) > limit {
            throw ImageError.roomExceeded(needed: self.written + UInt64(block.count), available: limit)
        }
        var written = 0
        while written < block.count {
            let result = pwrite(descriptor, base + written, block.count - written, off_t(position) + off_t(written))
            guard result > 0 else {
                let code = errno
                if OutOfSpace.matches(code: code) { throw OutOfSpace.filled(writing: url) }
                throw ImageError.writeFailed(url.path, String(cString: strerror(code)))
            }
            written += result
        }
        self.written += UInt64(block.count)
        let range = position..<position + UInt64(block.count)
        if let last = dataRanges.last, last.upperBound == range.lowerBound {
            dataRanges[dataRanges.count - 1] = last.lowerBound..<range.upperBound
        } else {
            dataRanges.append(range)
        }
    }

    // Sets the file's size to `size`, punches holes where no data was written, and flushes it to storage.
    func finish(size: UInt64) throws {
        guard size <= Self.largestDisk else { throw ImageError.unsupportedImage(.tooLarge(size)) }
        guard ftruncate(descriptor, off_t(size)) == 0 else {
            throw ImageError.writeFailed(url.path, String(cString: strerror(errno)))
        }
        var cursor: UInt64 = 0
        for range in dataRanges.sorted(by: { $0.lowerBound < $1.lowerBound }) + [size..<size] {
            try punchHole(from: cursor, to: range.lowerBound)
            cursor = max(cursor, range.upperBound)
        }
        guard fcntl(descriptor, F_FULLFSYNC) != -1 else {
            throw ImageError.writeFailed(url.path, String(cString: strerror(errno)))
        }
    }

    // Frees the whole file-system blocks between `start` and `end`, which hold only zeros.
    private func punchHole(from start: UInt64, to end: UInt64) throws {
        try Self.punchHole(descriptor, from: start, to: end, path: url.path)
    }

    private static func punchHole(_ descriptor: Int32, from start: UInt64, to end: UInt64, path: String) throws {
        let alignedStart = (start + holeAlignment - 1) / holeAlignment * holeAlignment
        let alignedEnd = end / holeAlignment * holeAlignment
        guard alignedEnd > alignedStart else { return }
        var hole = fpunchhole_t(
            fp_flags: 0, reserved: 0, fp_offset: off_t(alignedStart), fp_length: off_t(alignedEnd - alignedStart))
        guard fcntl(descriptor, F_PUNCHHOLE, &hole) == 0 else {
            throw ImageError.writeFailed(path, "cannot punch a hole: \(String(cString: strerror(errno)))")
        }
    }

    // Punches out the 4 KiB blocks of zeros in a file another tool wrote, as diskutil's conversion of an ASIF image,
    // which allocates some, and flushes it.
    static func sparsify(_ url: URL, stop: StopSignal? = nil) throws {
        let descriptor = open(url.path, O_RDWR)
        guard descriptor >= 0 else { throw ImageError.writeFailed(url.path, String(cString: strerror(errno))) }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw ImageError.writeFailed(url.path, String(cString: strerror(errno)))
        }
        let size = UInt64(max(status.st_size, 0))
        let chunk = 1 << 20
        var buffer = [UInt8](repeating: 0, count: chunk)
        var position: UInt64 = 0
        while position < size {
            if stop?.isRaised == true { throw CancellationError() }
            let data = lseek(descriptor, off_t(position), SEEK_DATA)
            guard data >= 0 else { break }
            let hole = lseek(descriptor, data, SEEK_HOLE)
            let end = UInt64(hole >= 0 ? hole : off_t(size))
            var offset = UInt64(data)
            var zeros: UInt64?
            while offset < end {
                let count = Int(min(UInt64(chunk), end - offset))
                let read = buffer.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, count, off_t(offset)) }
                guard read > 0 else { throw ImageError.writeFailed(url.path, String(cString: strerror(errno))) }
                var block = 0
                while block < read {
                    let length = min(Int(holeAlignment), read - block)
                    let isZero = buffer[block..<block + length].allSatisfy { $0 == 0 }
                    let at = offset + UInt64(block)
                    if isZero, length == Int(holeAlignment), at % holeAlignment == 0 {
                        if zeros == nil { zeros = at }
                    } else if let start = zeros {
                        try punchHole(descriptor, from: start, to: at, path: url.path)
                        zeros = nil
                    }
                    block += length
                }
                offset += UInt64(read)
            }
            if let start = zeros {
                try punchHole(descriptor, from: start, to: offset, path: url.path)
            }
            position = end
        }
        guard fcntl(descriptor, F_FULLFSYNC) != -1 else {
            throw ImageError.writeFailed(url.path, String(cString: strerror(errno)))
        }
    }
}

// Raised from another thread to stop work that runs on its own.
final class StopSignal: Sendable {
    private let raised = Atomic<Bool>(false)

    var isRaised: Bool { raised.load(ordering: .relaxed) }

    func raise() {
        raised.store(true, ordering: .relaxed)
    }
}
