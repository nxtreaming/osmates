import Foundation

// A UDF volume on one physical partition of 2048-byte blocks, read through a closure, as Microsoft's ISO images hold
// beside their ISO 9660 bridge. ECMA-167 3rd edition and OSTA UDF 1.02 to 2.01 define every structure read here.
public struct UDFVolume {
    // Reads `count` bytes at `offset` of the image; fewer at its end.
    public typealias Read = (_ offset: UInt64, _ count: Int) throws -> Data

    public static let blockSize = 2048
    static let recognitionStart: UInt64 = 16
    static let recognitionDescriptors = 64
    static let maximumDescriptors = 64
    public static let maximumDirectorySize = 4 << 20
    public static let maximumExtents = 4096
    public static let maximumContinuations = 16

    let size: UInt64
    let read: Read
    let partitionStart: UInt64
    let partitionLength: UInt64
    let root: UInt64

    public init(size: UInt64, read: @escaping Read) throws(UDFError) {
        try Self.checkRecognition(size: size, read: read)
        let anchor = try Self.anchor(size: size, read: read)
        let volume: (partitionStart: UInt64, partitionLength: UInt64, fileSet: UInt64)
        do {
            volume = try Self.descriptors(at: anchor.main, size: size, read: read)
        } catch {
            volume = try Self.descriptors(at: anchor.reserve, size: size, read: read)
        }
        guard volume.fileSet < volume.partitionLength else { throw .unreadable(.fileSet) }
        let fileSet = try Self.physicalBlock(volume.partitionStart + volume.fileSet, size: size, read: read)
        guard try Self.tag(fileSet, location: volume.fileSet) == 256 else { throw .unreadable(.fileSet) }
        self.size = size
        self.read = read
        partitionStart = volume.partitionStart
        partitionLength = volume.partitionLength
        root = try Self.longAddress(fileSet, at: 400)
    }

    // The file at `path`, its components compared without case; nil when there is none.
    public func file(at path: [String]) throws(UDFError) -> UDFFile? {
        var node = try entry(at: root)
        for (index, component) in path.enumerated() {
            guard node.isDirectory else { return nil }
            guard
                let child = try children(of: node).first(where: {
                    $0.name.caseInsensitiveCompare(component) == .orderedSame
                })
            else { return nil }
            node = try entry(at: child.location)
            if index == path.count - 1 {
                return node.isDirectory ? nil : UDFFile(volume: self, entry: node)
            }
        }
        return nil
    }

    // MARK: - Volume structure

    // BEA01, then NSR02 or NSR03, then TEA01, among ISO 9660's own descriptors.
    private static func checkRecognition(size: UInt64, read: Read) throws(UDFError) {
        var begun = false
        var nsr = false
        for index in 0..<UInt64(recognitionDescriptors) {
            let offset = (recognitionStart + index) * UInt64(blockSize)
            guard offset + 7 <= size else { break }
            let bytes = [UInt8](try reading { try read(offset, 7) })
            guard bytes.count == 7 else { break }
            switch String(decoding: bytes[1..<6], as: UTF8.self) {
            case "BEA01": begun = true
            case "NSR02", "NSR03": nsr = nsr || begun
            case "TEA01" where nsr: return
            case "TEA01": begun = false
            case "CD001", "CDW02", "BOOT2": break
            default: throw .notUDF
            }
        }
        throw .notUDF
    }

    private static func anchor(size: UInt64, read: Read) throws(UDFError) -> (main: Extent, reserve: Extent) {
        let blocks = size / UInt64(blockSize)
        guard blocks > 257 else { throw .unreadable(.anchor) }
        let last = blocks - 1
        for location in [256, last - 256, last] where location >= 256 {
            guard let block = try? physicalBlock(location, size: size, read: read),
                (try? tag(block, location: location)) == 2
            else { continue }
            return (Extent(block, at: 16), Extent(block, at: 24))
        }
        throw .unreadable(.anchor)
    }

    struct Extent {
        var length: UInt32
        var location: UInt32

        init(_ bytes: [UInt8], at offset: Int) {
            length = read32(bytes, offset)
            location = read32(bytes, offset + 4)
        }
    }

    // The prevailing partition and logical volume descriptors, the one partition the volume's one map names, and the
    // file set descriptor's block in it.
    private static func descriptors(at extent: Extent, size: UInt64, read: Read) throws(UDFError)
        -> (partitionStart: UInt64, partitionLength: UInt64, fileSet: UInt64)
    {
        var partitions: [(sequence: UInt32, number: UInt16, start: UInt64, length: UInt64)] = []
        var logical: (sequence: UInt32, block: [UInt8])?
        var location = UInt64(extent.location)
        var left = Int(extent.length) / blockSize
        var count = 0
        sequence: while left > 0 {
            guard count < maximumDescriptors else { throw .unreadable(.descriptorSequence) }
            count += 1
            left -= 1
            let block = try physicalBlock(location, size: size, read: read)
            let identifier = try tag(block, location: location)
            location += 1
            switch identifier {
            case 0, 8:
                break sequence
            case 3:
                // A pointer to the sequence's next extent.
                let next = Extent(block, at: 20)
                location = UInt64(next.location)
                left = Int(next.length) / blockSize
            case 5:
                let start = UInt64(read32(block, 188))
                let length = UInt64(read32(block, 192))
                partitions.append((read32(block, 16), read16(block, 22), start, length))
            case 6:
                let sequence = read32(block, 16)
                if logical.map({ sequence >= $0.sequence }) ?? true {
                    logical = (sequence, block)
                }
            default:
                break
            }
        }
        guard let logical, let first = partitions.first else { throw .unreadable(.descriptorSequence) }
        guard partitions.allSatisfy({ $0.number == first.number }) else { throw .unreadable(.partition) }
        let partition = partitions.max { $0.sequence < $1.sequence } ?? first
        let block = logical.block
        guard read32(block, 212) == UInt32(blockSize) else { throw .unreadable(.logicalVolume) }
        let tableLength = Int(read32(block, 264))
        guard read32(block, 268) == 1, tableLength >= 6, tableLength <= blockSize - 440 else {
            throw .unreadable(.partitionMap)
        }
        guard block[440] == 1, block[441] == 6, read16(block, 444) == partition.number else {
            throw .unreadable(.partitionMap)
        }
        guard partition.start * UInt64(blockSize) < size else { throw .unreadable(.partition) }
        guard read16(block, 256) == 0 else { throw .unreadable(.fileSet) }
        return (partition.start, partition.length, UInt64(read32(block, 252)))
    }
}

extension UDFVolume {
    // A file or directory as its (extended) file entry describes it: its length, and where its bytes are.
    struct Entry {
        var location: UInt64
        var isDirectory: Bool
        var length: UInt64
        var allocation: Allocation
    }

    enum Allocation {
        // Each extent's length, and its first block in the partition, nil for one that reads as zeros.
        case extents([(length: UInt64, block: UInt64?)])
        case embedded([UInt8])
    }

    struct Child {
        var name: String
        var location: UInt64
    }

    func entry(at location: UInt64) throws(UDFError) -> Entry {
        let block = try logicalBlock(location)
        let identifier = try Self.tag(block, location: location)
        let base: Int
        let lengths: Int
        switch identifier {
        case 261: (base, lengths) = (176, 168)
        case 266: (base, lengths) = (216, 208)
        default: throw .unreadable(.fileEntry)
        }
        let fileType = block[27]
        let flags = Self.read16(block, 34)
        let length = Self.read64(block, 56)
        if fileType == 4, length > UInt64(Self.maximumDirectorySize) { throw .unreadable(.directoryTooLarge) }
        let extendedAttributes = Int(Self.read32(block, lengths))
        let descriptors = Int(Self.read32(block, lengths + 4))
        guard extendedAttributes <= Self.blockSize, descriptors <= Self.blockSize,
            base + extendedAttributes + descriptors <= Self.blockSize
        else { throw .unreadable(.fileEntry) }
        let start = base + extendedAttributes
        let area = Array(block[start..<start + descriptors])
        let allocation: Allocation
        switch flags & 7 {
        case 0: allocation = .extents(try extents(area, width: 8, length: length))
        case 1: allocation = .extents(try extents(area, width: 16, length: length))
        case 3:
            guard length <= UInt64(area.count) else { throw .unreadable(.fileEntry) }
            allocation = .embedded(Array(area.prefix(Int(length))))
        default: throw .unreadable(.allocation)
        }
        return Entry(location: location, isDirectory: fileType == 4, length: length, allocation: allocation)
    }

    // Short or long allocation descriptors, and those of up to `maximumContinuations` allocation extent descriptors
    // they continue in. They must cover the file's length.
    private func extents(_ area: [UInt8], width: Int, length: UInt64) throws(UDFError)
        -> [(length: UInt64, block: UInt64?)]
    {
        var extents: [(length: UInt64, block: UInt64?)] = []
        var area = area
        var continuations = 0
        var covered: UInt64 = 0
        descriptors: while true {
            var offset = 0
            while offset + width <= area.count {
                let raw = Self.read32(area, offset)
                let size = UInt64(raw & 0x3FFF_FFFF)
                let kind = raw >> 30
                let block = UInt64(Self.read32(area, offset + 4))
                if width == 16, Self.read16(area, offset + 8) != 0 { throw .unreadable(.allocation) }
                offset += width
                guard size > 0 else { break descriptors }
                if kind == 3 {
                    continuations += 1
                    guard continuations <= Self.maximumContinuations else { throw .unreadable(.tooManyContinuations) }
                    let next = try logicalBlock(block)
                    guard try Self.tag(next, location: block) == 258 else { throw .unreadable(.allocation) }
                    let count = Int(Self.read32(next, 20))
                    guard count <= Self.blockSize - 24 else { throw .unreadable(.allocation) }
                    area = Array(next[24..<24 + count])
                    continue descriptors
                }
                guard extents.count < Self.maximumExtents else { throw .unreadable(.tooManyExtents) }
                if kind == 0 {
                    let blocks = (size + UInt64(Self.blockSize) - 1) / UInt64(Self.blockSize)
                    let (end, overflow) = block.addingReportingOverflow(blocks)
                    guard !overflow, end <= partitionLength else { throw .unreadable(.extentOutOfRange) }
                }
                extents.append((size, kind == 0 ? block : nil))
                covered += size
            }
            break
        }
        guard covered >= length else { throw .unreadable(.fileEntry) }
        return extents
    }

    func children(of directory: Entry) throws(UDFError) -> [Child] {
        guard directory.length <= UInt64(Self.maximumDirectorySize) else { throw .unreadable(.directoryTooLarge) }
        let (data, blocks) = try contents(of: directory)
        var children: [Child] = []
        var offset = 0
        while offset + 38 <= data.count {
            let block = blocks(offset)
            guard try Self.tag(Array(data[offset..<offset + 16]), location: block) == 257 else {
                throw .unreadable(.directory)
            }
            let characteristics = data[offset + 18]
            let nameLength = Int(data[offset + 19])
            let useLength = Int(Self.read16(data, offset + 36))
            let end = offset + 38 + useLength + nameLength
            guard end <= data.count else { throw .unreadable(.directory) }
            // Neither deleted nor the parent.
            if characteristics & 0x0C == 0, nameLength > 0, Self.read16(data, offset + 28) == 0,
                let name = Self.name(Array(data[end - nameLength..<end]))
            {
                children.append(Child(name: name, location: UInt64(Self.read32(data, offset + 24))))
            }
            offset = (end + 3) & ~3
        }
        return children
    }

    // A directory's bytes, and the block that holds each of them, which its descriptors' tags name.
    private func contents(of entry: Entry) throws(UDFError) -> ([UInt8], (Int) -> UInt64) {
        switch entry.allocation {
        case .embedded(let bytes):
            return (bytes, { [location = entry.location] _ in location })
        case .extents(let extents):
            var data: [UInt8] = []
            var starts: [(offset: Int, block: UInt64)] = []
            for extent in extents where data.count < Int(entry.length) {
                let take = Int(min(extent.length, entry.length - UInt64(data.count)))
                starts.append((data.count, extent.block ?? 0))
                if let block = extent.block {
                    let bytes = try readPartition(block: block, offset: 0, count: take)
                    data += bytes
                } else {
                    data += [UInt8](repeating: 0, count: take)
                }
            }
            return (
                data,
                { offset in
                    guard let start = starts.last(where: { $0.offset <= offset }) else { return 0 }
                    return start.block + UInt64((offset - start.offset) / Self.blockSize)
                }
            )
        }
    }

    // OSTA's CS0: 8-bit or 16-bit big-endian code points after a compression byte.
    static func name(_ bytes: [UInt8]) -> String? {
        guard let compression = bytes.first else { return nil }
        let units = bytes.dropFirst()
        switch compression {
        case 8:
            return String(String.UnicodeScalarView(units.map { Unicode.Scalar($0) }))
        case 16:
            guard units.count % 2 == 0 else { return nil }
            let pairs = stride(from: units.startIndex, to: units.endIndex, by: 2).map {
                UInt16(units[$0]) << 8 | UInt16(units[$0 + 1])
            }
            var name = ""
            var decoder = Unicode.UTF16()
            var iterator = pairs.makeIterator()
            while true {
                switch decoder.decode(&iterator) {
                case .scalarValue(let scalar): name.unicodeScalars.append(scalar)
                case .emptyInput: return name
                case .error: return nil
                }
            }
        default:
            return nil
        }
    }

    // MARK: - Blocks

    func logicalBlock(_ number: UInt64) throws(UDFError) -> [UInt8] {
        guard number < partitionLength else { throw .unreadable(.extentOutOfRange) }
        return try Self.physicalBlock(partitionStart + number, size: size, read: read)
    }

    func readPartition(block: UInt64, offset: UInt64, count: Int) throws(UDFError) -> [UInt8] {
        let (start, overflow) = (partitionStart + block).multipliedReportingOverflow(by: UInt64(Self.blockSize))
        let (at, past) = start.addingReportingOverflow(offset)
        guard !overflow, !past, at < size, UInt64(count) <= size - at else { throw .unreadable(.truncated) }
        let bytes = [UInt8](try Self.reading { try read(at, count) })
        guard bytes.count == count else { throw .unreadable(.truncated) }
        return bytes
    }

    static func physicalBlock(_ number: UInt64, size: UInt64, read: Read) throws(UDFError) -> [UInt8] {
        let (offset, overflow) = number.multipliedReportingOverflow(by: UInt64(blockSize))
        guard !overflow, offset < size, size - offset >= UInt64(blockSize) else { throw .unreadable(.truncated) }
        let bytes = [UInt8](try reading { try read(offset, blockSize) })
        guard bytes.count == blockSize else { throw .unreadable(.truncated) }
        return bytes
    }

    static func reading(_ body: () throws -> Data) throws(UDFError) -> Data {
        do {
            return try body()
        } catch {
            throw .unreadable(.truncated)
        }
    }

    // A descriptor tag's identifier, once its checksum and location hold; 0 for an unrecorded block.
    static func tag(_ bytes: [UInt8], location: UInt64) throws(UDFError) -> UInt16 {
        guard bytes.count >= 16 else { throw .unreadable(.truncated) }
        let identifier = read16(bytes, 0)
        if identifier == 0, bytes[0..<16].allSatisfy({ $0 == 0 }) { return 0 }
        var sum: UInt8 = 0
        for index in 0..<16 where index != 4 {
            sum &+= bytes[index]
        }
        guard sum == bytes[4] else { throw .unreadable(.checksum) }
        guard UInt64(read32(bytes, 12)) == location else { throw .unreadable(.location) }
        return identifier
    }

    // A long allocation descriptor's block, in the volume's one partition.
    static func longAddress(_ bytes: [UInt8], at offset: Int) throws(UDFError) -> UInt64 {
        guard read16(bytes, offset + 8) == 0 else { throw .unreadable(.fileSet) }
        return UInt64(read32(bytes, offset + 4))
    }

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

// A file's bytes over its extents; extents allocated but not recorded read as zeros.
public struct UDFFile {
    let volume: UDFVolume
    let entry: UDFVolume.Entry

    init(volume: UDFVolume, entry: UDFVolume.Entry) {
        self.volume = volume
        self.entry = entry
    }

    public var size: UInt64 { entry.length }

    // Up to `count` bytes at `offset`: fewer at the file's end.
    public func read(at offset: UInt64, count: Int) throws(UDFError) -> Data {
        guard offset < size, count > 0 else { return Data() }
        let wanted = min(UInt64(count), size - offset)
        switch entry.allocation {
        case .embedded(let bytes):
            return Data(bytes[Int(offset)..<Int(offset + wanted)])
        case .extents(let extents):
            var data = Data()
            var position: UInt64 = 0
            for extent in extents {
                let end = position + extent.length
                defer { position = end }
                let from = max(offset, position)
                let to = min(offset + wanted, end)
                guard from < to else { continue }
                if let block = extent.block {
                    data += try volume.readPartition(block: block, offset: from - position, count: Int(to - from))
                } else {
                    data += Data(count: Int(to - from))
                }
                if to == offset + wanted { break }
            }
            return data
        }
    }
}

public enum UDFError: Error, Hashable, Sendable {
    // No UDF volume recognition sequence: an ISO 9660-only image, or no disc image at all.
    case notUDF
    case unreadable(UDFProblem)
}

// What OSMates could not read of a UDF volume, in its own words; never bytes of the image.
public enum UDFProblem: String, Codable, Hashable, Sendable, CaseIterable {
    case truncated, checksum, location, anchor, descriptorSequence, partition, logicalVolume, partitionMap, fileSet
    case fileEntry, allocation, tooManyExtents, tooManyContinuations, extentOutOfRange, directory, directoryTooLarge

    public var words: String {
        switch self {
        case .truncated: "the image ends before its file system does"
        case .checksum: "a descriptor's checksum is wrong"
        case .location: "a descriptor is not where it says it is"
        case .anchor: "it has no anchor volume descriptor"
        case .descriptorSequence: "its volume descriptor sequence is incomplete"
        case .partition: "its partition descriptors disagree"
        case .logicalVolume: "its logical blocks are not 2048 bytes"
        case .partitionMap: "it has a partition map other than one physical partition"
        case .fileSet: "its file set descriptor is damaged"
        case .fileEntry: "a file entry is damaged"
        case .allocation: "a file's allocation descriptors are damaged"
        case .tooManyExtents: "a file has more than \(UDFVolume.maximumExtents) extents"
        case .tooManyContinuations:
            "a file's allocation descriptors continue more than "
                + "\(UDFVolume.maximumContinuations) times"
        case .extentOutOfRange: "a file lies outside its partition"
        case .directory: "a directory is damaged"
        case .directoryTooLarge: "a directory is larger than \(UDFVolume.maximumDirectorySize >> 20) MiB"
        }
    }
}
