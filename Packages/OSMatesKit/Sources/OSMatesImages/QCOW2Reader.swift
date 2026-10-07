import Compression
import Foundation

/// Reads a qcow2 disk image and writes its contents as a RAW disk, following QEMU's specification
/// (docs/interop/qcow2.txt): versions 2 and 3, with plain, zero and deflate-compressed clusters. Images that need
/// anything else, such as a backing file, encryption, an external data file, zstd compression or subclusters, are
/// refused rather than misread.
struct QCOW2Reader {
    struct Header: Equatable {
        var version: UInt32
        var clusterBits: UInt32
        var size: UInt64
        var l1Size: UInt32
        var l1TableOffset: UInt64

        var clusterSize: Int { 1 << Int(clusterBits) }
    }

    private let input: FileHandle
    let header: Header

    init(_ input: FileHandle) throws {
        self.input = input
        let bytes = try Self.read(input, at: 0, count: 112, allowShort: true)
        guard bytes.count >= 72, bytes.prefix(4) == Data([0x51, 0x46, 0x49, 0xFB]) else {
            throw ImageError.invalidArchive("not a qcow2 image")
        }
        let version = bytes.bigEndian(UInt32.self, at: 4)
        guard version == 2 || version == 3 else { throw ImageError.invalidArchive("qcow2 version \(version)") }
        guard bytes.bigEndian(UInt64.self, at: 8) == 0 else {
            throw ImageError.invalidArchive("qcow2 images with a backing file are not supported")
        }
        guard bytes.bigEndian(UInt32.self, at: 32) == 0 else {
            throw ImageError.invalidArchive("encrypted qcow2 images are not supported")
        }
        let clusterBits = bytes.bigEndian(UInt32.self, at: 20)
        guard (9...21).contains(clusterBits) else { throw ImageError.invalidArchive("cluster bits \(clusterBits)") }
        if version == 3 {
            guard bytes.count >= 104 else { throw ImageError.invalidArchive("short qcow2 header") }
            let incompatible = bytes.bigEndian(UInt64.self, at: 72)
            // Bit 0 marks an image that was not closed cleanly; its data is still valid. Bit 3 names the
            // compression type, which must be deflate.
            let understood: UInt64 = 1 << 0 | 1 << 3
            guard incompatible & ~understood == 0 else {
                throw ImageError.invalidArchive("unsupported qcow2 features \(String(incompatible, radix: 2))")
            }
            let headerLength = bytes.bigEndian(UInt32.self, at: 100)
            if incompatible & 1 << 3 != 0, headerLength > 104, bytes.count > 104, bytes[bytes.startIndex + 104] != 0 {
                throw ImageError.invalidArchive("only deflate-compressed qcow2 images are supported")
            }
        }
        header = Header(
            version: version,
            clusterBits: clusterBits,
            size: bytes.bigEndian(UInt64.self, at: 24),
            l1Size: bytes.bigEndian(UInt32.self, at: 36),
            l1TableOffset: bytes.bigEndian(UInt64.self, at: 40)
        )
    }

    /// Writes every allocated cluster to `output` at its guest offset, in order, and sets the disk's size.
    func read(into output: SparseFileWriter) throws {
        let clusterSize = header.clusterSize
        let entriesPerTable = clusterSize / 8
        let l1 = try Self.read(input, at: header.l1TableOffset, count: Int(header.l1Size) * 8)
        for l1Index in 0..<Int(header.l1Size) {
            let l2Offset = l1.bigEndian(UInt64.self, at: l1Index * 8) & Self.offsetMask
            guard l2Offset != 0 else { continue }
            let l2 = try Self.read(input, at: l2Offset, count: clusterSize)
            for l2Index in 0..<entriesPerTable {
                let guestOffset = UInt64(l1Index * entriesPerTable + l2Index) * UInt64(clusterSize)
                guard guestOffset < header.size else { break }
                let entry = l2.bigEndian(UInt64.self, at: l2Index * 8)
                if let cluster = try cluster(for: entry) {
                    // The last cluster may reach past the end of the disk.
                    let length = Int(min(UInt64(cluster.count), header.size - guestOffset))
                    try output.write(cluster.prefix(length), at: guestOffset)
                }
            }
        }
        try output.finish(size: header.size)
    }

    /// The data of the cluster an L2 entry describes, or nil when it reads as zeros.
    private func cluster(for entry: UInt64) throws -> Data? {
        let clusterSize = header.clusterSize
        if entry & 1 << 62 != 0 {
            // Compressed: the low bits give the host offset, the next ones the extra 512-byte sectors it spans.
            let offsetBits = UInt64(62 - (Int(header.clusterBits) - 8))
            let hostOffset = entry & ((1 << offsetBits) - 1)
            let sectors = ((entry & ((1 << 62) - 1)) >> offsetBits) + 1
            // The compressed data starts mid-sector, so it may run into one more sector.
            let compressed = try Self.read(
                input, at: hostOffset, count: Int(sectors) * 512 - Int(hostOffset % 512), allowShort: true)
            return try Self.inflate(compressed, size: clusterSize)
        }
        let hostOffset = entry & Self.offsetMask
        // Version 3 marks clusters that read as zeros with bit 0; unallocated ones have no offset.
        if hostOffset == 0 || (header.version == 3 && entry & 1 != 0) {
            return nil
        }
        return try Self.read(input, at: hostOffset, count: clusterSize, allowShort: true)
    }

    /// Bits 9 to 55 of a table entry hold a cluster-aligned offset in the image file.
    private static let offsetMask: UInt64 = 0x00FF_FFFF_FFFF_FE00

    /// Decompresses raw DEFLATE data, as qcow2 stores compressed clusters, into exactly `size` bytes.
    private static func inflate(_ compressed: Data, size: Int) throws -> Data {
        var output = Data(count: size)
        let written = output.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) -> Int in
            compressed.withUnsafeBytes { (source: UnsafeRawBufferPointer) -> Int in
                guard let target = destination.bindMemory(to: UInt8.self).baseAddress,
                    let origin = source.bindMemory(to: UInt8.self).baseAddress
                else { return 0 }
                return compression_decode_buffer(target, size, origin, source.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written == size else { throw ImageError.invalidArchive("a compressed cluster does not decompress") }
        return output
    }

    private static func read(_ handle: FileHandle, at offset: UInt64, count: Int, allowShort: Bool = false) throws
        -> Data
    {
        try handle.seek(toOffset: offset)
        let data = try handle.read(upToCount: count) ?? Data()
        guard allowShort || data.count == count else { throw ImageError.truncatedArchive }
        return data
    }
}

extension Data {
    /// The big-endian integer at `offset`.
    fileprivate func bigEndian<Value: FixedWidthInteger>(_ type: Value.Type, at offset: Int) -> Value {
        var value: Value = 0
        for byte in self[startIndex + offset..<startIndex + offset + MemoryLayout<Value>.size] {
            value = value << 8 | Value(byte)
        }
        return value
    }
}
