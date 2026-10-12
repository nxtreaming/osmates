import Darwin
import Foundation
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

    init(creating url: URL, stop: StopSignal? = nil) throws {
        descriptor = open(url.path, O_RDWR | O_CREAT | O_TRUNC, 0o644)
        guard descriptor >= 0 else { throw ImageError.writeFailed(url.path, String(cString: strerror(errno))) }
        self.url = url
        self.stop = stop
    }

    deinit {
        close(descriptor)
    }

    // Writes `data` at `offset`, skipping the blocks of it that are all zeros.
    func write(_ data: Data, at offset: UInt64) throws {
        if stop?.isRaised == true { throw CancellationError() }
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
        var written = 0
        while written < block.count {
            let result = pwrite(descriptor, base + written, block.count - written, off_t(position) + off_t(written))
            guard result > 0 else { throw ImageError.writeFailed(url.path, String(cString: strerror(errno))) }
            written += result
        }
        let range = position..<position + UInt64(block.count)
        if let last = dataRanges.last, last.upperBound == range.lowerBound {
            dataRanges[dataRanges.count - 1] = last.lowerBound..<range.upperBound
        } else {
            dataRanges.append(range)
        }
    }

    // Sets the file's size to `size`, punches holes where no data was written, and flushes it to storage.
    func finish(size: UInt64) throws {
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
        let alignedStart = (start + Self.holeAlignment - 1) / Self.holeAlignment * Self.holeAlignment
        let alignedEnd = end / Self.holeAlignment * Self.holeAlignment
        guard alignedEnd > alignedStart else { return }
        var hole = fpunchhole_t(
            fp_flags: 0, reserved: 0, fp_offset: off_t(alignedStart), fp_length: off_t(alignedEnd - alignedStart))
        guard fcntl(descriptor, F_PUNCHHOLE, &hole) == 0 else {
            throw ImageError.writeFailed(url.path, "cannot punch a hole: \(String(cString: strerror(errno)))")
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
