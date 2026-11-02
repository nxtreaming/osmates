import Darwin
import Foundation
import OSMatesDomain

// A guest disk as a reader of another app's format presents it: its size, its bytes, zeros where nothing is
// allocated, and the guest ranges that may hold data (ADR-0117).
protocol VirtualDisk: AnyObject {
    var size: UInt64 { get }
    // Exactly `count` bytes inside the disk.
    func read(at offset: UInt64, count: Int) throws -> Data
    // Sorted and merged.
    func allocatedRanges() throws -> [Range<UInt64>]
}

extension VirtualDisk {
    // The disk's ranges with data into `writer`, whose zero blocks it skips, then its size; `reporting` gets the bytes
    // read so far.
    func copy(into writer: SparseFileWriter, size: UInt64? = nil, reporting: ((UInt64) -> Void)? = nil) throws {
        var read: UInt64 = 0
        for range in try allocatedRanges() {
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
        try allocatedRanges().reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
    }
}

// Sorted and merged ranges, as `allocatedRanges` gives them.
enum Ranges {
    static func merged(_ ranges: [Range<UInt64>]) -> [Range<UInt64>] {
        var result: [Range<UInt64>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) where !range.isEmpty {
            if let last = result.last, last.upperBound >= range.lowerBound {
                result[result.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                result.append(range)
            }
        }
        return result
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

    func allocatedRanges() throws -> [Range<UInt64>] {
        try input.dataExtents()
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
