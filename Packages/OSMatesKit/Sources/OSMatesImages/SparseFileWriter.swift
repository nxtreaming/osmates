import Darwin
import Foundation
import OSMatesDomain
import Synchronization

// Writes a disk image so that zeros take no space. It writes only the blocks that hold data, punches the gap a write
// skipped past the file's end as soon as it is written, and when it finishes punches holes everywhere else: APFS keeps
// such a gap as a hole only when it is large, and otherwise fills it with zeros on disk.
final class SparseFileWriter {
    static let blockSize = 64 * 1024
    // The unit holes are punched in: APFS's block size.
    static let holeAlignment: UInt64 = 4096
    // More than APFS fills of one skipped gap before it is punched: on macOS 27 a gap of 15 MiB was filled, one of
    // 16 MiB stayed a hole.
    static let filledGap: UInt64 = 16 << 20

    private let descriptor: Int32
    // Whether it closes the descriptor, which a handed one stays with its owner.
    private let owns: Bool
    let url: URL
    // The blocks written, whole ones of `holeAlignment`, merged when they touch, in write order.
    private var dataRanges: [Range<UInt64>] = []
    // The furthest any write reached.
    private var end: UInt64 = 0
    // Holes are punched only on a volume that keeps them; F_FULLFSYNC falls back to fsync where the volume refuses it
    // (ADR-0147 point 8).
    private let punchesHoles: Bool

    private let stop: StopSignal?
    // The bytes the disk may take on the volume, and those its writes took so far.
    private let limit: UInt64?
    private(set) var written: UInt64 = 0
    private let calls: Calls

    // No machine's disk is larger, so no untrusted image writes past it (ADR-0090).
    static let largestDisk = MachineConfiguration.maximumDiskSize

    init(creating url: URL, stop: StopSignal? = nil, limit: UInt64? = nil, calls: Calls = .system) throws {
        descriptor = open(url.path, O_RDWR | O_CREAT | O_TRUNC, 0o644)
        guard descriptor >= 0 else { throw OutOfSpace.writeError(errno, path: url.path) }
        owns = true
        punchesHoles = true
        self.url = url
        self.stop = stop
        self.limit = limit
        self.calls = calls
    }

    // Over a file a client opened and emptied, which it names by `name` only in errors.
    init(handed descriptor: Int32, name: String, stop: StopSignal? = nil) {
        self.descriptor = descriptor
        owns = false
        punchesHoles = fpathconf(descriptor, _PC_MIN_HOLE_SIZE) > 0
        url = URL(filePath: name)
        self.stop = stop
        limit = nil
        calls = .system
    }

    deinit {
        if owns { close(descriptor) }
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
            guard result > 0 else { throw OutOfSpace.writeError(errno, path: url.path) }
            written += result
        }
        self.written += UInt64(block.count)
        let range = position..<position + UInt64(block.count)
        if punchesHoles, position > end {
            try punchHole(from: end, to: position)
        }
        end = max(end, range.upperBound)
        let lower = range.lowerBound / Self.holeAlignment * Self.holeAlignment
        let upper = (range.upperBound + Self.holeAlignment - 1) / Self.holeAlignment * Self.holeAlignment
        if let last = dataRanges.last, last.lowerBound <= lower, last.upperBound >= lower {
            dataRanges[dataRanges.count - 1] = last.lowerBound..<max(last.upperBound, upper)
        } else {
            dataRanges.append(lower..<upper)
        }
    }

    // All of `input`, in pieces of 1 MiB, then its size; a read that ends early throws `short`.
    func copy(from input: ImageInput, short: any Error) throws {
        var offset: UInt64 = 0
        while offset < input.size {
            let chunk = try input.read(at: offset, count: 1 << 20)
            guard !chunk.isEmpty else { throw short }
            try write(chunk, at: offset)
            offset += UInt64(chunk.count)
        }
        try finish(size: input.size)
    }

    // Sets the file's size to `size`, punches holes where no data was written, and flushes it to storage; a volume
    // that fills at any of these is VolumeFilled, as at a write.
    func finish(size: UInt64) throws {
        guard size <= Self.largestDisk else { throw ImageError.unsupportedImage(.tooLarge(size)) }
        guard ftruncate(descriptor, off_t(size)) == 0 else { throw OutOfSpace.writeError(errno, path: url.path) }
        if punchesHoles {
            var cursor: UInt64 = 0
            for range in dataRanges.sorted(by: { $0.lowerBound < $1.lowerBound }) + [size..<size] {
                try punchHole(from: cursor, to: range.lowerBound)
                cursor = max(cursor, range.upperBound)
            }
        }
        try Self.synchronize(descriptor, path: url.path, owned: owns, calls: calls)
    }

    // F_FULLFSYNC, or fsync on a volume of the person's that refuses it.
    static func synchronize(_ descriptor: Int32, path: String, owned: Bool = true, calls: Calls = .system) throws {
        var code = calls.fullSynchronize(descriptor)
        if !owned, code == ENOTSUP || code == EINVAL || code == ENOTTY {
            code = calls.synchronize(descriptor)
        }
        guard code == 0 else { throw OutOfSpace.writeError(code, path: path) }
    }

    // Frees the whole file-system blocks between `start` and `end`, which hold only zeros.
    private func punchHole(from start: UInt64, to end: UInt64) throws {
        try Self.punchHole(descriptor, from: start, to: end, path: url.path, calls: calls)
    }

    private static func punchHole(
        _ descriptor: Int32, from start: UInt64, to end: UInt64, path: String, calls: Calls
    ) throws {
        let alignedStart = (start + holeAlignment - 1) / holeAlignment * holeAlignment
        let alignedEnd = end / holeAlignment * holeAlignment
        guard alignedEnd > alignedStart else { return }
        let code = calls.punchHole(descriptor, off_t(alignedStart), off_t(alignedEnd - alignedStart))
        guard code == 0 else { throw OutOfSpace.writeError(code, path: path, doing: "cannot punch a hole") }
    }

    // Punches out the 4 KiB blocks of zeros in a file another tool wrote, as diskutil's conversion of an ASIF image,
    // which allocates some, and flushes it.
    static func sparsify(_ url: URL, stop: StopSignal? = nil, calls: Calls = .system) throws {
        let descriptor = open(url.path, O_RDWR)
        guard descriptor >= 0 else { throw OutOfSpace.writeError(errno, path: url.path) }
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
                        try punchHole(descriptor, from: start, to: at, path: url.path, calls: calls)
                        zeros = nil
                    }
                    block += length
                }
                offset += UInt64(read)
            }
            if let start = zeros {
                try punchHole(descriptor, from: start, to: offset, path: url.path, calls: calls)
            }
            position = end
        }
        try synchronize(descriptor, path: url.path, calls: calls)
    }

    // The calls that free and flush a file's blocks, each returning 0 or its errno; tests make them fail as a full
    // volume would, which no real volume does on demand.
    struct Calls: Sendable {
        var punchHole: @Sendable (_ descriptor: Int32, _ offset: off_t, _ length: off_t) -> Int32
        var fullSynchronize: @Sendable (_ descriptor: Int32) -> Int32
        var synchronize: @Sendable (_ descriptor: Int32) -> Int32

        static let system = Calls(
            punchHole: { descriptor, offset, length in
                var hole = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: offset, fp_length: length)
                return fcntl(descriptor, F_PUNCHHOLE, &hole) == 0 ? 0 : errno
            },
            fullSynchronize: { fcntl($0, F_FULLFSYNC) != -1 ? 0 : errno },
            synchronize: { fsync($0) == 0 ? 0 : errno })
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
