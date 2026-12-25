import Compression
import Foundation
import OSMatesDomain

// QEMU's docs/interop/qcow2.rst, read from an untrusted file within the bounds of ADR-0090.
final class QCOW2Reader {
    struct Header: Equatable {
        var version: UInt32
        var clusterBits: UInt32
        var size: UInt64
        var l1Size: UInt32
        var l1TableOffset: UInt64
        var extendedL2: Bool

        var clusterSize: Int { 1 << Int(clusterBits) }
        // Each cluster of an extended L2 entry has 32 subclusters.
        var subclusterSize: Int { clusterSize / 32 }
        var l2Entries: Int { clusterSize / (extendedL2 ? 16 : 8) }
    }

    // QEMU's QCOW_MAX_L1_SIZE.
    static let largestL1: UInt64 = 32 << 20

    let header: Header
    // The internal snapshots' table, which only an import reads (ADR-0117).
    let snapshotCount: UInt32
    let snapshotsOffset: UInt64
    private let input: ImageInput
    // The entries that cover the virtual size, the only ones read.
    private let l1: [UInt64]
    private var l2Cache: [Int: Data] = [:]

    convenience init(_ handle: FileHandle) throws {
        try self.init(ImageInput(handle))
    }

    init(_ input: ImageInput) throws {
        self.input = input
        let bytes = [UInt8](try input.read(at: 0, count: 112))
        guard bytes.count >= 72, bytes.starts(with: [0x51, 0x46, 0x49, 0xFB]) else {
            throw ImageError.invalidArchive("not a qcow2 image")
        }
        let version = Self.big32(bytes, 4)
        guard version == 2 || version == 3 else { throw Self.refused(.qcow2Version(version)) }
        guard Self.big64(bytes, 8) == 0 else { throw Self.refused(.qcow2BackingFile) }
        guard Self.big32(bytes, 32) == 0 else { throw Self.refused(.qcow2Encrypted) }
        let clusterBits = Self.big32(bytes, 20)
        guard (9...21).contains(clusterBits) else { throw Self.malformed("its clusters are 2^\(clusterBits) bytes") }
        let clusterSize = UInt64(1) << clusterBits
        var extendedL2 = false
        if version == 3 {
            guard bytes.count >= 104 else { throw Self.refused(.truncated) }
            let headerLength = UInt64(Self.big32(bytes, 100))
            guard headerLength >= 104, headerLength <= clusterSize else {
                throw Self.malformed("its header says it is \(headerLength) bytes long")
            }
            let incompatible = Self.big64(bytes, 72)
            // Bit 0 marks an image not closed cleanly, whose data is still valid.
            if incompatible & 1 << 1 != 0 { throw Self.refused(.qcow2Corrupt) }
            if incompatible & 1 << 2 != 0 { throw Self.refused(.qcow2ExternalDataFile) }
            let known: UInt64 = 1 << 0 | 1 << 1 | 1 << 2 | 1 << 3 | 1 << 4
            guard incompatible & ~known == 0 else { throw Self.refused(.qcow2Features(incompatible & ~known)) }
            if incompatible & 1 << 3 != 0 {
                guard headerLength > 104, bytes.count > 104 else {
                    throw Self.malformed("it names a compression type its header lacks")
                }
                guard bytes[104] == 0 else { throw Self.refused(bytes[104] == 1 ? .qcow2Zstd : .qcow2Features(1 << 3)) }
            }
            extendedL2 = incompatible & 1 << 4 != 0
            guard !extendedL2 || clusterBits >= 14 else {
                throw Self.malformed("its extended L2 entries need clusters of 16 KiB or more")
            }
        }
        let size = Self.big64(bytes, 24)
        guard size <= SparseFileWriter.largestDisk else { throw Self.refused(.tooLarge(size)) }
        guard size >= 512, size % 512 == 0 else {
            throw Self.malformed("its disk is \(size) bytes, not whole 512-byte blocks")
        }
        let header = Header(
            version: version, clusterBits: clusterBits, size: size, l1Size: Self.big32(bytes, 36),
            l1TableOffset: Self.big64(bytes, 40), extendedL2: extendedL2)
        let covered = UInt64(header.l2Entries) * clusterSize
        let needed = (size + covered - 1) / covered
        guard UInt64(header.l1Size) >= needed else {
            throw Self.malformed("its L1 table has \(header.l1Size) entries, fewer than its disk needs")
        }
        guard UInt64(header.l1Size) * 8 <= Self.largestL1 else {
            throw Self.malformed("its L1 table is larger than 32 MiB")
        }
        let (l1End, overflow) = header.l1TableOffset.addingReportingOverflow(needed * 8)
        guard header.l1TableOffset % clusterSize == 0, !overflow, l1End <= input.size else {
            throw Self.malformed("its L1 table lies outside the file or is not aligned")
        }
        let table = [UInt8](try input.read(exactly: Int(needed) * 8, at: header.l1TableOffset))
        var l1: [UInt64] = []
        l1.reserveCapacity(Int(needed))
        for index in 0..<Int(needed) {
            let entry = Self.big64(table, index * 8)
            guard entry & Self.l1Reserved == 0 else { throw Self.malformed("an L1 entry has reserved bits set") }
            let offset = entry & Self.offsetMask
            if offset != 0 {
                guard offset % clusterSize == 0, offset < input.size, input.size - offset >= clusterSize else {
                    throw Self.malformed("an L2 table lies outside the file or is not aligned")
                }
            }
            l1.append(offset)
        }
        self.header = header
        self.l1 = l1
        snapshotCount = Self.big32(bytes, 60)
        snapshotsOffset = Self.big64(bytes, 64)
    }

    // Bits 9 to 55 of a table entry hold a cluster-aligned offset in the image file.
    static let offsetMask: UInt64 = 0x00FF_FFFF_FFFF_FE00
    static let l1Reserved: UInt64 = 0x7F00_0000_0000_01FF
    static let l2Reserved: UInt64 = 0x3F00_0000_0000_01FE

    enum Cluster: Equatable {
        case zeros
        case data(UInt64)
        case compressed(UInt64, length: Int)
        // Extended L2: the host cluster and the subclusters allocated in it.
        case subclusters(UInt64, allocated: UInt32)
    }

    // The bytes the disk's clusters with data take at most, counted before anything is written.
    func allocation() throws -> UInt64 {
        var total: UInt64 = 0
        try forEachCluster { guest, cluster in
            let length = UInt64(min(UInt64(header.clusterSize), header.size - guest))
            let bytes: UInt64 =
                switch cluster {
                case .zeros: 0
                case .data, .compressed: length
                case .subclusters(_, let allocated):
                    min(length, UInt64(allocated.nonzeroBitCount) * UInt64(header.subclusterSize))
                }
            let (sum, overflow) = total.addingReportingOverflow(bytes)
            guard !overflow else { throw Self.malformed("its allocation overflows") }
            total = sum
        }
        return total
    }

    // The guest ranges of the clusters with data.
    func forEachAllocatedRange(_ body: (Range<UInt64>) throws -> Void) throws {
        var pending: Range<UInt64>?
        try forEachCluster { guest, cluster in
            guard cluster != .zeros else { return }
            let end = min(guest + UInt64(header.clusterSize), header.size)
            if let last = pending, last.upperBound == guest {
                pending = last.lowerBound..<end
            } else {
                if let pending { try body(pending) }
                pending = guest..<end
            }
        }
        if let pending { try body(pending) }
    }

    var tableBytes: Int { l1.count * 8 }

    static let largestSnapshotCount: UInt32 = 1024

    // How many internal snapshots it has, and how many of them hold a machine's state, as QEMU's
    // qcow2_read_snapshots reads its table.
    func snapshots() throws -> (count: Int, withState: Int) {
        guard snapshotCount > 0 else { return (0, 0) }
        guard snapshotCount <= Self.largestSnapshotCount else {
            throw Self.malformed("it has \(snapshotCount) snapshots")
        }
        var offset = snapshotsOffset
        guard offset % 8 == 0 else { throw Self.malformed("its snapshot table is not aligned") }
        var withState = 0
        for _ in 0..<snapshotCount {
            let entry = [UInt8](try input.read(exactly: 40, at: offset))
            let idSize = UInt64(Self.big16(entry, 12))
            let nameSize = UInt64(Self.big16(entry, 14))
            let stateSize = UInt64(Self.big32(entry, 32))
            let extraSize = UInt64(Self.big32(entry, 36))
            guard extraSize <= 1024 else { throw Self.malformed("a snapshot's extra data is too long") }
            var largeState: UInt64 = 0
            if extraSize >= 8 {
                largeState = Self.big64([UInt8](try input.read(exactly: 8, at: offset + 40)), 0)
            }
            if stateSize != 0 || largeState != 0 { withState += 1 }
            let length = 40 + extraSize + idSize + nameSize
            let (next, overflow) = offset.addingReportingOverflow((length + 7) / 8 * 8)
            guard !overflow, next <= input.size else {
                throw Self.malformed("its snapshot table lies outside the file")
            }
            offset = next
        }
        return (Int(snapshotCount), withState)
    }

    // Writes every cluster with data to `output` at its guest offset, in order, and sets the disk's size.
    func read(into output: SparseFileWriter) throws {
        try forEachCluster { guest, cluster in
            let length = Int(min(UInt64(header.clusterSize), header.size - guest))
            switch cluster {
            case .zeros:
                break
            case .data, .compressed:
                try output.write(try data(of: cluster).prefix(length), at: guest)
            case .subclusters(let host, let allocated):
                let size = header.subclusterSize
                for index in 0..<32 where allocated & 1 << UInt32(index) != 0 && index * size < length {
                    let piece = try padded(at: host + UInt64(index * size), count: min(size, length - index * size))
                    try output.write(piece, at: guest + UInt64(index * size))
                }
            }
        }
        try output.finish(size: header.size)
    }

    // The disk's bytes at a guest offset, through the tables, for the boot check.
    func read(at offset: UInt64, count: Int) throws -> Data {
        guard offset < header.size else { return Data() }
        let end = min(header.size, offset + UInt64(count))
        var result = Data()
        var position = offset
        let clusterSize = UInt64(header.clusterSize)
        while position < end {
            let guest = position / clusterSize * clusterSize
            let cluster = try lookUp(guest)
            let bytes = try data(of: cluster)
            let start = Int(position - guest)
            let stop = Int(min(end - guest, clusterSize))
            result.append(bytes[start..<stop])
            position = guest + UInt64(stop)
        }
        return result
    }

    private func forEachCluster(_ body: (UInt64, Cluster) throws -> Void) throws {
        let clusterSize = UInt64(header.clusterSize)
        for (l1Index, l2Offset) in l1.enumerated() where l2Offset != 0 {
            let table = [UInt8](try l2Table(l1Index))
            for l2Index in 0..<header.l2Entries {
                let (index, overflow) = UInt64(l1Index).multipliedReportingOverflow(by: UInt64(header.l2Entries))
                let (guest, overflow2) = (index + UInt64(l2Index)).multipliedReportingOverflow(by: clusterSize)
                guard !overflow, !overflow2 else { throw Self.malformed("a guest offset overflows") }
                guard guest < header.size else { break }
                try body(guest, try cluster(table, l2Index))
            }
        }
    }

    private func lookUp(_ guest: UInt64) throws -> Cluster {
        let clusterSize = UInt64(header.clusterSize)
        let index = guest / clusterSize
        let l1Index = Int(index / UInt64(header.l2Entries))
        guard l1Index < l1.count, l1[l1Index] != 0 else { return .zeros }
        let table = [UInt8](try l2Table(l1Index))
        return try cluster(table, Int(index % UInt64(header.l2Entries)))
    }

    private func l2Table(_ l1Index: Int) throws -> Data {
        if let cached = l2Cache[l1Index] { return cached }
        let table = try input.read(exactly: header.clusterSize, at: l1[l1Index])
        if l2Cache.count >= 64 { l2Cache.removeAll() }
        l2Cache[l1Index] = table
        return table
    }

    private func cluster(_ table: [UInt8], _ index: Int) throws -> Cluster {
        let width = header.extendedL2 ? 16 : 8
        let entry = Self.big64(table, index * width)
        let bitmap = header.extendedL2 ? Self.big64(table, index * width + 8) : 0
        if entry & 1 << 62 != 0 {
            guard bitmap == 0 else { throw Self.malformed("a compressed cluster has a subcluster bitmap") }
            let offsetBits = UInt64(62 - (Int(header.clusterBits) - 8))
            let host = entry & ((1 << offsetBits) - 1)
            guard host >> 56 == 0 else { throw Self.malformed("a compressed cluster's offset has reserved bits set") }
            let sectors = ((entry & ((1 << 62) - 1)) >> offsetBits) + 1
            let length = sectors * 512 - host % 512
            // The last sector of the file's last compressed run may be cut short.
            let fileEnd = (input.size + 511) / 512 * 512
            guard host < input.size, length <= fileEnd - host else {
                throw Self.malformed("a compressed cluster lies outside the file")
            }
            return .compressed(host, length: Int(length))
        }
        guard entry & Self.l2Reserved == 0 else { throw Self.malformed("an L2 entry has reserved bits set") }
        let host = entry & Self.offsetMask
        if header.extendedL2 || header.version == 2 {
            guard entry & 1 == 0 else { throw Self.malformed("an L2 entry has reserved bits set") }
        } else if entry & 1 != 0 {
            return .zeros
        }
        if header.extendedL2 {
            let allocated = UInt32(truncatingIfNeeded: bitmap)
            let zeros = UInt32(truncatingIfNeeded: bitmap >> 32)
            guard allocated & zeros == 0 else { throw Self.malformed("a subcluster is both allocated and zero") }
            guard host != 0 else {
                guard allocated == 0 else { throw Self.malformed("an unallocated cluster has allocated subclusters") }
                return .zeros
            }
            try checkPlain(host)
            return allocated == 0 ? .zeros : .subclusters(host, allocated: allocated)
        }
        guard host != 0 else { return .zeros }
        try checkPlain(host)
        return .data(host)
    }

    // A plain cluster starts before the file's end; past it, it reads zeros, as QEMU's file driver pads it.
    private func checkPlain(_ host: UInt64) throws {
        guard host % UInt64(header.clusterSize) == 0 else { throw Self.malformed("a data cluster is not aligned") }
        guard host < input.size else { throw Self.refused(.truncated) }
    }

    private func data(of cluster: Cluster) throws -> Data {
        switch cluster {
        case .zeros:
            return Data(count: header.clusterSize)
        case .data(let host):
            return try padded(at: host, count: header.clusterSize)
        case .compressed(let host, let length):
            return try Self.inflate(try input.read(at: host, count: length), size: header.clusterSize)
        case .subclusters(let host, let allocated):
            var bytes = Data(count: header.clusterSize)
            let size = header.subclusterSize
            for index in 0..<32 where allocated & 1 << UInt32(index) != 0 {
                bytes.replaceSubrange(
                    index * size..<(index + 1) * size, with: try padded(at: host + UInt64(index * size), count: size))
            }
            return bytes
        }
    }

    private func padded(at offset: UInt64, count: Int) throws -> Data {
        var bytes = try input.read(at: offset, count: count)
        if bytes.count < count {
            bytes.append(Data(count: count - bytes.count))
        }
        return bytes
    }

    // qcow2 stores compressed clusters as raw DEFLATE, which decompresses into exactly one cluster.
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
        guard written == size else { throw malformed("a compressed cluster does not decompress") }
        return output
    }

    private static func refused(_ problem: DiskImageProblem) -> ImageError {
        .unsupportedImage(problem)
    }

    private static func malformed(_ reason: String) -> ImageError {
        .unsupportedImage(.malformed(reason))
    }

    private static func big16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    private static func big32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        bytes[offset..<offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }

    private static func big64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        bytes[offset..<offset + 8].reduce(0) { $0 << 8 | UInt64($1) }
    }
}
