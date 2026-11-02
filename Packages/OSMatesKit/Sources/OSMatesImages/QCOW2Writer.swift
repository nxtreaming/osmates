import Darwin
import Foundation
import OSMatesDomain

// A disk as qcow2 version 3, by QEMU's docs/interop/qcow2.rst, written front to back into a file a client opened
// (ADR-0147 point 8): 64 KiB clusters, 16-bit refcounts, a 112-byte header with no extensions, no compression,
// snapshots or backing file. L1 is cluster 1; each 512 MiB of the disk with data gets its data clusters and then its L2
// table; the refcount table and blocks come last, and the header goes into cluster 0 last of all, so a cut file has no
// magic. Zero clusters stay unallocated, which reads as zeros without a backing file.
final class QCOW2Writer {
    static let clusterBits: UInt32 = 16
    static let clusterSize = 1 << clusterBits
    static let l2Entries = clusterSize / 8
    // What one L2 table covers.
    static let regionSize = UInt64(l2Entries) * UInt64(clusterSize)
    static let refcountOrder: UInt32 = 4
    static let refcountsPerBlock = clusterSize / 2
    static let headerLength: UInt32 = 112
    // Entries carry bit 63: refcount exactly one.
    static let copied: UInt64 = 1 << 63
    static let largestDisk = SparseFileWriter.largestDisk

    private let descriptor: Int32
    private let path: String
    private let stop: StopSignal?
    let size: UInt64
    // The next cluster to write, counted from the file's start.
    private var next: UInt64 = 2
    private var l1: [UInt64]

    init(handed descriptor: Int32, path: String, size: UInt64, stop: StopSignal? = nil) throws {
        guard size > 0, size <= Self.largestDisk else { throw ImageError.unsupportedImage(.tooLarge(size)) }
        self.descriptor = descriptor
        self.path = path
        self.stop = stop
        self.size = size
        l1 = Array(repeating: 0, count: Int(Self.l1Size(for: size)))
    }

    static func l1Size(for size: UInt64) -> UInt64 {
        (size + regionSize - 1) / regionSize
    }

    // The whole clusters the disk's ranges touch, merged, the last cut at the disk's end, and the bytes they cover:
    // two extents in one cluster make one cluster, read and placed once.
    static func clusters(of ranges: [Range<UInt64>], size: UInt64) -> (ranges: [Range<UInt64>], bytes: UInt64) {
        let cluster = UInt64(clusterSize)
        var touched: [Range<UInt64>] = []
        for range in ranges where !range.isEmpty {
            let lower = range.lowerBound / cluster * cluster
            let upper = min((range.upperBound + cluster - 1) / cluster * cluster, size)
            guard lower < upper else { continue }
            if let last = touched.last, last.upperBound >= lower {
                touched[touched.count - 1] = last.lowerBound..<max(last.upperBound, upper)
            } else {
                touched.append(lower..<upper)
            }
        }
        return (touched, touched.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) })
    }

    // What a file takes at most whose data clusters cover `data` bytes, as `clusters(of:size:)` counts them: those
    // clusters, the header, L1, an L2 table a region and the refcounts.
    static func needed(size: UInt64, data: UInt64) -> UInt64 {
        let cluster = UInt64(clusterSize)
        let used = 2 + (data + cluster - 1) / cluster + l1Size(for: size)
        let blocks = (used + UInt64(refcountsPerBlock) - 1) / UInt64(refcountsPerBlock) + 1
        let table = (blocks * 8 + cluster - 1) / cluster + 1
        return (used + blocks + table) * cluster
    }

    // The clusters the disk's ranges touch, each once; `progress` gets the bytes read and their total. Returns the
    // file's size.
    func write(_ disk: any VirtualDisk, progress: (UInt64, UInt64) -> Void) throws -> UInt64 {
        let (clusters, total) = Self.clusters(of: try disk.allocatedRanges(), size: size)
        let cluster = UInt64(Self.clusterSize)
        var read: UInt64 = 0
        var cursor = clusters.startIndex
        for region in 0..<UInt64(l1.count) {
            let start = region * Self.regionSize
            let end = min(start + Self.regionSize, size)
            var l2 = [UInt64](repeating: 0, count: Self.l2Entries)
            var used = false
            while cursor < clusters.endIndex, clusters[cursor].upperBound <= start { cursor += 1 }
            var index = cursor
            while index < clusters.endIndex, clusters[index].lowerBound < end {
                let range = clusters[index].clamped(to: start..<end)
                var offset = range.lowerBound
                while offset < range.upperBound {
                    if stop?.isRaised == true { throw CancellationError() }
                    let count = Int(min(cluster, range.upperBound - offset))
                    let data = try disk.read(at: offset, count: count)
                    read += UInt64(count)
                    progress(read, total)
                    if data.contains(where: { $0 != 0 }) {
                        let at = try place(data)
                        l2[Int((offset - start) / cluster)] = at | Self.copied
                        used = true
                    }
                    offset += cluster
                }
                index += 1
            }
            if used {
                l1[Int(region)] = try place(Self.bigEndian(l2)) | Self.copied
            }
        }
        try put(Self.bigEndian(l1), at: UInt64(Self.clusterSize))
        let (tableOffset, tableClusters) = try writeRefcounts()
        try put(header(refcountTable: tableOffset, clusters: tableClusters), at: 0)
        let length = next * UInt64(Self.clusterSize)
        guard ftruncate(descriptor, off_t(length)) == 0 else { throw failure(errno) }
        try SparseFileWriter.synchronize(descriptor, path: path, owned: false)
        return length
    }

    // The table and its blocks, sized so that they count themselves: every cluster from 0 to the last is used once.
    private func writeRefcounts() throws -> (offset: UInt64, clusters: UInt32) {
        let perBlock = UInt64(Self.refcountsPerBlock)
        let cluster = UInt64(Self.clusterSize)
        let start = next
        var blocks: UInt64 = 0
        var table: UInt64 = 0
        while true {
            let total = start + table + blocks
            let neededBlocks = (total + perBlock - 1) / perBlock
            let neededTable = (neededBlocks * 8 + cluster - 1) / cluster
            if neededBlocks == blocks, neededTable == table { break }
            (blocks, table) = (neededBlocks, neededTable)
        }
        let total = start + table + blocks
        var entries = [UInt64](repeating: 0, count: Int(table * cluster / 8))
        for block in 0..<blocks {
            entries[Int(block)] = (start + table + block) * cluster
        }
        try put(Self.bigEndian(entries), at: start * cluster)
        for block in 0..<blocks {
            if stop?.isRaised == true { throw CancellationError() }
            let first = block * perBlock
            let count = Int(min(perBlock, total - first))
            var counts = [UInt8](repeating: 0, count: Self.clusterSize)
            for index in 0..<count {
                counts[index * 2 + 1] = 1
            }
            try put(Data(counts), at: (start + table + block) * cluster)
        }
        next = total
        guard table <= UInt64(UInt32.max) else { throw ImageError.unsupportedImage(.tooLarge(size)) }
        return (start * cluster, UInt32(table))
    }

    private func header(refcountTable: UInt64, clusters: UInt32) -> Data {
        var bytes = [UInt8](repeating: 0, count: Int(Self.headerLength))
        func put32(_ value: UInt32, _ at: Int) {
            for index in 0..<4 { bytes[at + index] = UInt8(truncatingIfNeeded: value >> (24 - 8 * index)) }
        }
        func put64(_ value: UInt64, _ at: Int) {
            for index in 0..<8 { bytes[at + index] = UInt8(truncatingIfNeeded: value >> (56 - 8 * index)) }
        }
        bytes[0...3] = [0x51, 0x46, 0x49, 0xFB]
        put32(3, 4)
        put32(Self.clusterBits, 20)
        put64(size, 24)
        put32(UInt32(l1.count), 36)
        put64(UInt64(Self.clusterSize), 40)
        put64(refcountTable, 48)
        put32(clusters, 56)
        put32(Self.refcountOrder, 96)
        put32(Self.headerLength, 100)
        // Byte 104, the compression type, is zlib's 0; the header extensions end at once, with a zero type.
        return Data(bytes)
    }

    // At the next free cluster.
    private func place(_ data: Data) throws -> UInt64 {
        let offset = next * UInt64(Self.clusterSize)
        try put(data, at: offset)
        next += 1
        return offset
    }

    private func put(_ data: Data, at offset: UInt64) throws {
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard let base = bytes.baseAddress else { return }
            var done = 0
            while done < bytes.count {
                let result = pwrite(descriptor, base + done, bytes.count - done, off_t(offset) + off_t(done))
                if result < 0, errno == EINTR { continue }
                guard result > 0 else { throw failure(errno) }
                done += result
            }
        }
    }

    private func failure(_ code: Int32) -> any Error {
        if OutOfSpace.matches(code: code) { return OutOfSpace.filled(writing: URL(filePath: path)) }
        return ImageError.writeFailed(path, String(cString: strerror(code)))
    }

    static func bigEndian(_ values: [UInt64]) -> Data {
        var data = Data(capacity: values.count * 8)
        for value in values {
            withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
        }
        return data
    }
}
