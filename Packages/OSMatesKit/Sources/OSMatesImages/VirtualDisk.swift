import Darwin
import Foundation
import OSMatesDomain

// A guest disk as a reader of another app's format presents it: its size, its bytes, zeros where nothing is
// allocated, and the guest ranges that may hold data (ADR-0117).
protocol VirtualDisk: AnyObject {
    var size: UInt64 { get }
    // Exactly `count` bytes inside the disk.
    func read(at offset: UInt64, count: Int) throws -> Data
    // In order and merged, one at a time: a small image's tables can give more of them than fit in memory.
    func forEachAllocatedRange(_ body: (Range<UInt64>) throws -> Void) throws
}

extension VirtualDisk {
    // The disk's ranges with data into `writer`, whose zero blocks it skips, then its size; `reporting` gets the bytes
    // read so far.
    func copy(into writer: SparseFileWriter, size: UInt64? = nil, reporting: ((UInt64) -> Void)? = nil) throws {
        var read: UInt64 = 0
        try forEachAllocatedRange { range in
            var offset = range.lowerBound
            while offset < range.upperBound {
                let count = Int(min(UInt64(1 << 20), range.upperBound - offset))
                try writer.write(try self.read(at: offset, count: count), at: offset)
                offset += UInt64(count)
                read += UInt64(count)
                reporting?(read)
            }
        }
        try writer.finish(size: max(size ?? self.size, self.size))
    }

    // The bytes the ranges take.
    func allocatedBytes() throws -> UInt64 {
        var bytes: UInt64 = 0
        try forEachAllocatedRange { bytes += $0.upperBound - $0.lowerBound }
        return bytes
    }
}

enum Ranges {
    // The union of `count` layers' ranges, in order and merged. `next` gives a layer's first range that ends after an
    // offset, which may start before it.
    static func union(
        of count: Int, next: (_ layer: Int, _ offset: UInt64) throws -> Range<UInt64>?,
        body: (Range<UInt64>) throws -> Void
    ) throws {
        var heads: [Range<UInt64>?] = []
        for layer in 0..<count {
            heads.append(try next(layer, 0))
        }
        var pending: Range<UInt64>?
        while true {
            var first: Range<UInt64>?
            for case let head? in heads where head.lowerBound < first?.lowerBound ?? .max {
                first = head
            }
            guard let first else { break }
            var merged = first
            if let pending {
                if pending.upperBound >= first.lowerBound {
                    merged = pending.lowerBound..<max(pending.upperBound, first.upperBound)
                } else {
                    try body(pending)
                }
            }
            pending = merged
            for layer in 0..<count {
                if let head = heads[layer], head.upperBound <= merged.upperBound {
                    heads[layer] = try next(layer, merged.upperBound)
                }
            }
        }
        if let pending { try body(pending) }
    }
}

// A RAW file, whose data extents are its allocated ranges.
final class RawDisk: VirtualDisk {
    private let input: ImageInput
    let size: UInt64

    init(_ input: ImageInput) throws(ImportProblem) {
        guard input.size % 512 == 0, input.size >= 512 else { throw .malformed(.diskSize) }
        guard input.size <= SparseFileWriter.largestDisk else { throw .tooLarge(input.size) }
        self.input = input
        size = input.size
    }

    func read(at offset: UInt64, count: Int) throws -> Data {
        var data = try input.read(at: offset, count: count)
        if data.count < count {
            data.append(Data(count: count - data.count))
        }
        return data
    }

    func forEachAllocatedRange(_ body: (Range<UInt64>) throws -> Void) throws {
        try Ranges.union(of: 1, next: { _, offset in input.nextExtent(from: offset) }, body: body)
    }
}

extension QCOW2Reader: VirtualDisk {
    var size: UInt64 { header.size }
}

// Little-endian fields of an untrusted header.
enum LittleEndian {
    static func read16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    static func read32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(bytes[offset + $1]) << (8 * $1) }
    }

    static func read64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        (0..<8).reduce(0) { $0 | UInt64(bytes[offset + $1]) << (8 * $1) }
    }
}
