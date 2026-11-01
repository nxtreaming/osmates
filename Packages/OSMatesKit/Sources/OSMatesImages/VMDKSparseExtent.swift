import Compression
import Foundation
import OSMatesDomain

// A hosted sparse VMDK extent ('KDMV', versions 1 to 3) by the VMDK 5.0 technical note and QEMU's block/vmdk.c: its
// header or its stream footer, the grain directory and tables, and plain, zeroed and deflate-compressed grains, each
// field bounded before use (ADR-0117).
final class VMDKSparseExtent {
    struct Header: Equatable {
        var version: UInt32
        var flags: UInt32
        var capacity: UInt64
        var grainSize: UInt64
        var descriptorOffset: UInt64
        var descriptorSize: UInt64
        var gtesPerGT: UInt32
        var gdOffset: UInt64
        var uncleanShutdown: Bool
        var compressAlgorithm: UInt16

        var zeroedGrains: Bool { flags & 1 << 2 != 0 }
        var compressed: Bool { flags & 1 << 16 != 0 }
        var markers: Bool { flags & 1 << 17 != 0 }
        var grainBytes: Int { Int(grainSize) * 512 }
    }

    static let magic: [UInt8] = Array("KDMV".utf8)
    static let gdAtEnd = UInt64.max
    static let largestDirectory: UInt64 = 32 << 20
    static let cachedTables = 64

    let header: Header
    let name: String
    private let input: ImageInput
    private let directory: [UInt32]
    private var tables: [Int: [UInt32]] = [:]
    private var lastGrain: (offset: UInt64, data: Data)?

    static func isSparse(_ head: Data) -> Bool {
        head.count >= 4 && Array(head.prefix(4)) == magic
    }

    init(_ input: ImageInput, name: String) throws(ImportProblem) {
        self.input = input
        self.name = name
        var bytes = try Self.read(input, 512, at: 0)
        guard Array(bytes[0..<4]) == Self.magic else { throw .malformed(.vmdkHeader) }
        var header = try Self.header(bytes)
        if header.gdOffset == Self.gdAtEnd {
            // A stream image keeps its grain directory's place in a footer: a marker, the header again, and the end.
            // The marker's value is the one sector that follows, which writers set and QEMU does not check.
            guard input.size >= 1536 else { throw .malformed(.vmdkHeader) }
            let footer = try Self.read(input, 1536, at: input.size - 1536)
            guard LittleEndian.read32(footer, 8) == 0,
                LittleEndian.read32(footer, 12) == 3, Array(footer[512..<516]) == Self.magic,
                LittleEndian.read64(footer, 1024) == 0, LittleEndian.read32(footer, 1032) == 0,
                LittleEndian.read32(footer, 1036) == 0
            else { throw .malformed(.vmdkHeader) }
            bytes = Array(footer[512..<1024])
            let descriptor = (header.descriptorOffset, header.descriptorSize)
            header = try Self.header(bytes)
            guard header.gdOffset != Self.gdAtEnd else { throw .malformed(.vmdkHeader) }
            (header.descriptorOffset, header.descriptorSize) = descriptor
        }
        guard header.capacity > 0, header.capacity <= SparseFileWriter.largestDisk / 512 else {
            throw .tooLarge(header.capacity &* 512)
        }
        let perTable = UInt64(header.gtesPerGT) * header.grainSize
        let entries = (header.capacity + perTable - 1) / perTable
        let (directoryEnd, overflow) = header.gdOffset.multipliedReportingOverflow(by: 512)
        guard entries * 4 <= Self.largestDirectory, !overflow, header.gdOffset > 0,
            directoryEnd < input.size, input.size - directoryEnd >= entries * 4
        else { throw .malformed(.grainTable) }
        let table = try Self.read(input, Int(entries) * 4, at: directoryEnd)
        directory = (0..<Int(entries)).map { LittleEndian.read32(table, $0 * 4) }
        for entry in directory where entry != 0 {
            let (start, overflow) = UInt64(entry).multipliedReportingOverflow(by: 512)
            guard !overflow, start < input.size, input.size - start >= UInt64(header.gtesPerGT) * 4 else {
                throw .malformed(.grainTable)
            }
        }
        self.header = header
    }

    // The embedded descriptor of a monolithic sparse or stream image, nil for an extent of a split disk.
    func descriptor() throws(ImportProblem) -> Data? {
        guard header.descriptorOffset > 0, header.descriptorSize > 0 else { return nil }
        let (start, overflow) = header.descriptorOffset.multipliedReportingOverflow(by: 512)
        let (length, longer) = header.descriptorSize.multipliedReportingOverflow(by: 512)
        guard !overflow, !longer, length <= UInt64(VMDKDescriptor.largestDescriptor), start < input.size else {
            throw .malformed(.vmdkDescriptor)
        }
        let count = Int(min(length, input.size - start))
        do {
            return try input.read(at: start, count: count)
        } catch {
            throw .malformed(.vmdkDescriptor)
        }
    }

    private static func header(_ bytes: [UInt8]) throws(ImportProblem) -> Header {
        let version = LittleEndian.read32(bytes, 4)
        guard (1...3).contains(version) else { throw .unsupported(.vmdkVersion) }
        let header = Header(
            version: version, flags: LittleEndian.read32(bytes, 8), capacity: LittleEndian.read64(bytes, 12),
            grainSize: LittleEndian.read64(bytes, 20), descriptorOffset: LittleEndian.read64(bytes, 28),
            descriptorSize: LittleEndian.read64(bytes, 36), gtesPerGT: LittleEndian.read32(bytes, 44),
            gdOffset: LittleEndian.read64(bytes, 56), uncleanShutdown: bytes[72] != 0,
            compressAlgorithm: LittleEndian.read16(bytes, 77))
        guard header.grainSize >= 8, header.grainSize <= 2048, header.grainSize & (header.grainSize - 1) == 0 else {
            throw .malformed(.vmdkHeader)
        }
        guard (1...512).contains(header.gtesPerGT) else { throw .malformed(.vmdkHeader) }
        // With flag bit 0, the line-end bytes show that no transfer changed them.
        if header.flags & 1 != 0, Array(bytes[73..<77]) != [0x0A, 0x20, 0x0D, 0x0A] {
            throw .malformed(.vmdkHeader)
        }
        if header.compressed {
            guard header.compressAlgorithm == 1 else { throw .unsupported(.vmdkCompression) }
            guard header.markers else { throw .unsupported(.vmdkCompression) }
        }
        return header
    }

    private static func read(_ input: ImageInput, _ count: Int, at offset: UInt64) throws(ImportProblem) -> [UInt8] {
        do {
            return [UInt8](try input.read(exactly: count, at: offset))
        } catch {
            throw .malformed(.vmdkHeader)
        }
    }

    var size: UInt64 { header.capacity * 512 }

    enum Grain: Equatable {
        // Read through to the parent, or zeros without one.
        case unallocated
        case zeros
        case data(UInt64)
    }

    // The grain that holds the extent's sector `sector`.
    func grain(at sector: UInt64) throws(ImportProblem) -> Grain {
        let index = sector / header.grainSize
        let tableIndex = Int(index / UInt64(header.gtesPerGT))
        guard tableIndex < directory.count, directory[tableIndex] != 0 else { return .unallocated }
        let table = try self.table(tableIndex)
        let entry = table[Int(index % UInt64(header.gtesPerGT))]
        switch entry {
        case 0: return .unallocated
        case 1 where header.zeroedGrains: return .zeros
        default: return .data(UInt64(entry))
        }
    }

    private func table(_ index: Int) throws(ImportProblem) -> [UInt32] {
        if let cached = tables[index] { return cached }
        let count = Int(header.gtesPerGT)
        let bytes = try Self.read(input, count * 4, at: UInt64(directory[index]) * 512)
        let table = (0..<count).map { LittleEndian.read32(bytes, $0 * 4) }
        if tables.count >= Self.cachedTables { tables.removeAll() }
        tables[index] = table
        return table
    }

    // A grain's bytes at its sector in the file: plain, where a grain past the file's end reads zeros, or compressed
    // behind a marker that names the grain's first sector.
    func grainData(at fileSector: UInt64, firstSector: UInt64) throws(ImportProblem) -> Data {
        if let lastGrain, lastGrain.offset == fileSector { return lastGrain.data }
        let start = fileSector * 512
        let bytes = header.grainBytes
        let data: Data
        if header.compressed {
            data = try inflate(at: start, firstSector: firstSector)
        } else {
            guard start < input.size else { throw .malformed(.grainTable) }
            var plain: Data
            do {
                plain = try input.read(at: start, count: bytes)
            } catch {
                throw .malformed(.grainTable)
            }
            if plain.count < bytes {
                plain.append(Data(count: bytes - plain.count))
            }
            data = plain
        }
        lastGrain = (fileSector, data)
        return data
    }

    // A marker (the grain's sector and the length), then zlib: CM 8, CINFO up to 7, no dictionary, FCHECK, raw
    // DEFLATE, which Compression decodes, and the Adler-32 of what it gave. Only the disk's last grain is shorter.
    private func inflate(at start: UInt64, firstSector: UInt64) throws(ImportProblem) -> Data {
        let grain = header.grainBytes
        guard start < input.size, input.size - start >= 14 else { throw .malformed(.compressedGrain) }
        let marker = try Self.read(input, 12, at: start)
        let lba = LittleEndian.read64(marker, 0)
        let length = Int(LittleEndian.read32(marker, 8))
        guard lba == firstSector, (6...grain + 1024).contains(length), input.size - start - 12 >= UInt64(length) else {
            throw .malformed(.compressedGrain)
        }
        let compressed = try Self.read(input, length, at: start + 12)
        let cmf = compressed[0]
        let flg = compressed[1]
        guard cmf & 0x0F == 8, cmf >> 4 <= 7, flg & 0x20 == 0, (UInt16(cmf) << 8 | UInt16(flg)) % 31 == 0 else {
            throw .malformed(.compressedGrain)
        }
        let body = compressed[2..<length - 4]
        let expected =
            UInt32(compressed[length - 4]) << 24 | UInt32(compressed[length - 3]) << 16
            | UInt32(compressed[length - 2]) << 8 | UInt32(compressed[length - 1])
        var output = [UInt8](repeating: 0, count: grain + 1)
        let written = output.withUnsafeMutableBufferPointer { target -> Int in
            body.withUnsafeBufferPointer { source -> Int in
                guard let destination = target.baseAddress, let origin = source.baseAddress else { return 0 }
                return compression_decode_buffer(destination, grain + 1, origin, source.count, nil, COMPRESSION_ZLIB)
            }
        }
        let lastGrainBytes = Int(min(UInt64(grain), header.capacity * 512 - firstSector * 512))
        guard written == grain || (written == lastGrainBytes && written > 0) else {
            throw .malformed(.compressedGrain)
        }
        let result = Array(output[0..<written])
        guard Self.adler32(result) == expected else { throw .malformed(.compressedGrain) }
        return Data(result) + Data(count: grain - written)
    }

    static func adler32(_ bytes: [UInt8]) -> UInt32 {
        var a: UInt32 = 1
        var b: UInt32 = 0
        var index = 0
        while index < bytes.count {
            let end = min(index + 5552, bytes.count)
            for byte in bytes[index..<end] {
                a &+= UInt32(byte)
                b &+= a
            }
            a %= 65521
            b %= 65521
            index = end
        }
        return b << 16 | a
    }

    // The sectors of the extent its grain tables give data or zeros, as ranges of its own sectors.
    func allocatedSectors() throws(ImportProblem) -> [Range<UInt64>] {
        var ranges: [Range<UInt64>] = []
        for (tableIndex, entry) in directory.enumerated() where entry != 0 {
            let table = try self.table(tableIndex)
            for (index, grain) in table.enumerated() where grain != 0 {
                let first = (UInt64(tableIndex) * UInt64(header.gtesPerGT) + UInt64(index)) * header.grainSize
                guard first < header.capacity else { break }
                let end = min(first + header.grainSize, header.capacity)
                if let last = ranges.last, last.upperBound == first {
                    ranges[ranges.count - 1] = last.lowerBound..<end
                } else {
                    ranges.append(first..<end)
                }
            }
        }
        return ranges
    }

    // Grains with data, which the room check counts; zeroed grains take none.
    func dataGrains() throws(ImportProblem) -> UInt64 {
        var count: UInt64 = 0
        for (tableIndex, entry) in directory.enumerated() where entry != 0 {
            let table = try self.table(tableIndex)
            for (index, grain) in table.enumerated() where grain > 1 || (grain == 1 && !header.zeroedGrains) {
                let first = (UInt64(tableIndex) * UInt64(header.gtesPerGT) + UInt64(index)) * header.grainSize
                guard first < header.capacity else { break }
                count += 1
            }
        }
        return count
    }
}
