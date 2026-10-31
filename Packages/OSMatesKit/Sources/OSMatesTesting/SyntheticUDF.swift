import Foundation
import OSMatesDomain

// A UDF image as Microsoft's ISOs lay it out: the recognition sequence at sector 16, the anchor at 256, the volume
// descriptor sequence after it, one physical partition, and file entries with short allocation descriptors. Each
// option breaks or varies one thing, for the reader's tests and the `udf` fuzz target.
public struct SyntheticUDF: Sendable {
    public static let blockSize = 2048

    public enum Descriptors: Sendable {
        case short, long, embedded
    }

    public struct Layout: Sendable {
        public var extended = false
        public var descriptors = Descriptors.short
        // Each extent's bytes, the last taking the rest; nil puts the file in one extent.
        public var extentSize: Int?
        // Allocation descriptors in each block before it continues in the next; nil fills each block.
        public var descriptorsPerBlock: Int?
        // Extents allocated but not recorded, which read as zeros.
        public var unrecorded: Set<Int> = []
        // An information length other than the bytes', such as one past what the extents hold.
        public var length: UInt64?

        public init(
            extended: Bool = false, descriptors: Descriptors = .short, extentSize: Int? = nil,
            descriptorsPerBlock: Int? = nil, unrecorded: Set<Int> = [], length: UInt64? = nil
        ) {
            self.extended = extended
            self.descriptors = descriptors
            self.extentSize = extentSize
            self.descriptorsPerBlock = descriptorsPerBlock
            self.unrecorded = unrecorded
            self.length = length
        }
    }

    public indirect enum Node: Sendable {
        case file(String, [UInt8], Layout = Layout())
        case directory(String, [Node], Layout = Layout())
        // An entry its directory marks deleted.
        case deleted(String)
        // A name in CS0's 16-bit form.
        case wide(Node)
    }

    public var root: [Node]
    public var recognizes = true
    // The anchor only at the image's last block less 256.
    public var anchorAtEnd = false
    // 1, one physical partition; 2, a metadata or sparable one.
    public var mapType: UInt8 = 1
    public var blockSizeInVolume = UInt32(blockSize)
    // Another information length for the root directory, such as 5 MiB.
    public var rootLength: UInt64?

    public init(root: [Node]) {
        self.root = root
    }

    // The 26300 ISO's shape: sources\install.wim and sources\boot.wim, and a few files at the root.
    public static func windows(installImage: [UInt8], name: String = "install.wim", layout: Layout = Layout())
        -> SyntheticUDF
    {
        SyntheticUDF(root: [
            .file("bootmgr.efi", Array("bootmgr".utf8)),
            .directory(
                "sources",
                [
                    .file("boot.wim", Array("MSWIM".utf8) + [0, 0, 0]),
                    .file(name, installImage, layout),
                    .file("lang.ini", Array("[Available UI Languages]\r\nen-us = 3\r\n".utf8)),
                ]),
        ])
    }

    public var bytes: [UInt8] {
        var writer = Writer()
        let fileSet = writer.allocate()
        let rootEntry = writer.directory(
            root, parent: nil, layout: Layout(length: rootLength))
        var fileSetBlock = [UInt8](repeating: 0, count: Self.blockSize)
        Self.put32(&fileSetBlock, 400, UInt32(Self.blockSize))
        Self.put32(&fileSetBlock, 404, UInt32(rootEntry))
        writer.blocks[fileSet] = Self.tagged(256, fileSetBlock, location: UInt32(fileSet))

        let partitionStart = 320
        let partitionLength = writer.next
        var image = [UInt8](repeating: 0, count: (partitionStart + partitionLength + 300) * Self.blockSize)
        func place(_ block: [UInt8], at sector: Int) {
            image.replaceSubrange(sector * Self.blockSize..<sector * Self.blockSize + block.count, with: block)
        }
        if recognizes {
            for (index, identifier) in ["CD001", "BEA01", "NSR02", "TEA01"].enumerated() {
                var block = [UInt8](repeating: 0, count: 7)
                block[0] = index == 0 ? 1 : 0
                block.replaceSubrange(1..<6, with: Array(identifier.utf8))
                block[6] = 1
                place(block, at: 16 + index)
            }
        }
        let lastBlock = image.count / Self.blockSize - 1
        for sequence in [257, 273] {
            var partition = [UInt8](repeating: 0, count: Self.blockSize)
            Self.put32(&partition, 16, 1)
            partition.replaceSubrange(25..<31, with: Array("+NSR02".utf8))
            Self.put32(&partition, 184, 1)
            Self.put32(&partition, 188, UInt32(partitionStart))
            Self.put32(&partition, 192, UInt32(partitionLength))
            place(Self.tagged(5, partition, location: UInt32(sequence)), at: sequence)
            var volume = [UInt8](repeating: 0, count: Self.blockSize)
            Self.put32(&volume, 16, 2)
            Self.put32(&volume, 212, blockSizeInVolume)
            volume.replaceSubrange(217..<236, with: Array("*OSTA UDF Compliant".utf8))
            Self.put32(&volume, 248, UInt32(Self.blockSize))
            Self.put32(&volume, 252, UInt32(fileSet))
            Self.put32(&volume, 268, 1)
            if mapType == 1 {
                Self.put32(&volume, 264, 6)
                volume[440] = 1
                volume[441] = 6
                Self.put16(&volume, 442, 1)
            } else {
                Self.put32(&volume, 264, 64)
                volume[440] = 2
                volume[441] = 64
            }
            place(Self.tagged(6, volume, location: UInt32(sequence + 1)), at: sequence + 1)
            place(
                Self.tagged(8, [UInt8](repeating: 0, count: Self.blockSize), location: UInt32(sequence + 2)),
                at: sequence + 2)
        }
        for location in anchorAtEnd ? [lastBlock - 256] : [256] {
            var anchor = [UInt8](repeating: 0, count: Self.blockSize)
            Self.put32(&anchor, 16, UInt32(16 * Self.blockSize))
            Self.put32(&anchor, 20, 257)
            Self.put32(&anchor, 24, UInt32(16 * Self.blockSize))
            Self.put32(&anchor, 28, 273)
            place(Self.tagged(2, anchor, location: UInt32(location)), at: location)
        }
        for (number, block) in writer.blocks {
            place(block, at: partitionStart + number)
        }
        return image
    }

    // Logical blocks from 0 in the partition, each written once.
    struct Writer {
        var blocks: [Int: [UInt8]] = [:]
        var next = 0

        mutating func allocate(_ count: Int = 1) -> Int {
            defer { next += max(count, 1) }
            return next
        }

        // Returns the directory's file entry's block.
        mutating func directory(_ nodes: [Node], parent: Int?, layout: Layout) -> Int {
            let entry = allocate()
            var children: [(name: [UInt8], location: Int, isDirectory: Bool, deleted: Bool)] = []
            for node in nodes {
                var node = node
                var wide = false
                if case .wide(let inner) = node {
                    node = inner
                    wide = true
                }
                switch node {
                case .file(let name, let bytes, let layout):
                    children.append((SyntheticUDF.name(name, wide: wide), file(bytes, layout: layout), false, false))
                case .directory(let name, let inner, let layout):
                    let location = directory(inner, parent: entry, layout: layout)
                    children.append((SyntheticUDF.name(name, wide: wide), location, true, false))
                case .deleted(let name):
                    children.append((SyntheticUDF.name(name, wide: wide), file([1], layout: Layout()), false, true))
                case .wide:
                    break
                }
            }
            // The directory's identifiers, with the blocks they will land in once its extent is known.
            var records: [(characteristics: UInt8, name: [UInt8], location: Int)] = [(0x0A, [], parent ?? entry)]
            records += children.map { child in
                let characteristics: UInt8 = (child.isDirectory ? 0x02 : 0) | (child.deleted ? 0x04 : 0)
                return (characteristics, child.name, child.location)
            }
            let size = records.reduce(0) { $0 + SyntheticUDF.identifierLength($1.name) }
            let start = layout.descriptors == .embedded ? entry : next
            var data: [UInt8] = []
            for record in records {
                let block = layout.descriptors == .embedded ? entry : start + data.count / SyntheticUDF.blockSize
                data += SyntheticUDF.identifier(
                    record.characteristics, name: record.name, location: record.location, block: block)
            }
            precondition(data.count == size)
            write(entry: entry, isDirectory: true, bytes: data, layout: layout)
            return entry
        }

        mutating func file(_ bytes: [UInt8], layout: Layout) -> Int {
            let entry = allocate()
            write(entry: entry, isDirectory: false, bytes: bytes, layout: layout)
            return entry
        }

        mutating func write(entry: Int, isDirectory: Bool, bytes: [UInt8], layout: Layout) {
            var block = [UInt8](repeating: 0, count: SyntheticUDF.blockSize)
            SyntheticUDF.put16(&block, 20, 4)
            block[27] = isDirectory ? 4 : 5
            let lengths = layout.extended ? 208 : 168
            let base = layout.extended ? 216 : 176
            SyntheticUDF.put64(&block, 56, layout.length ?? UInt64(bytes.count))
            var descriptors: [UInt8]
            switch layout.descriptors {
            case .embedded:
                SyntheticUDF.put16(&block, 34, 3)
                descriptors = bytes
            case .short, .long:
                SyntheticUDF.put16(&block, 34, layout.descriptors == .short ? 0 : 1)
                var extents: [[UInt8]] = []
                var offset = 0
                repeat {
                    let size = min(layout.extentSize ?? max(bytes.count, 1), bytes.count - offset)
                    let chunk = Array(bytes[offset..<offset + size])
                    let isRecorded = !layout.unrecorded.contains(extents.count)
                    let blocks = (max(size, 1) + SyntheticUDF.blockSize - 1) / SyntheticUDF.blockSize
                    let first = isRecorded ? allocate(blocks) : 0
                    if isRecorded {
                        for index in 0..<blocks {
                            let piece = Array(
                                chunk.dropFirst(index * SyntheticUDF.blockSize).prefix(SyntheticUDF.blockSize))
                            put(first + index, piece)
                        }
                    }
                    extents.append(
                        SyntheticUDF.allocation(
                            length: UInt32(size) | (isRecorded ? 0 : 1 << 30), block: UInt32(first),
                            long: layout.descriptors == .long))
                    offset += size
                } while offset < bytes.count
                descriptors = chain(extents, layout: layout, entryRoom: SyntheticUDF.blockSize - base)
            }
            SyntheticUDF.put32(&block, lengths + 4, UInt32(descriptors.count))
            block.replaceSubrange(base..<base + descriptors.count, with: descriptors)
            blocks[entry] = SyntheticUDF.tagged(layout.extended ? 266 : 261, block, location: UInt32(entry))
        }

        mutating func put(_ number: Int, _ bytes: [UInt8]) {
            blocks[number] = bytes + [UInt8](repeating: 0, count: SyntheticUDF.blockSize - bytes.count)
        }

        // The descriptors the entry holds, and allocation extent descriptors for the rest.
        mutating func chain(_ extents: [[UInt8]], layout: Layout, entryRoom: Int) -> [UInt8] {
            let width = extents.first?.count ?? 8
            let fitsInEntry = min(layout.descriptorsPerBlock ?? Int.max, entryRoom / width)
            guard extents.count > fitsInEntry else { return extents.flatMap { $0 } }
            var head = Array(extents.prefix(fitsInEntry - 1))
            var rest = Array(extents.dropFirst(fitsInEntry - 1))
            var location = allocate()
            head.append(
                SyntheticUDF.allocation(
                    length: UInt32(SyntheticUDF.blockSize) | 3 << 30, block: UInt32(location), long: width == 16))
            while true {
                let perBlock = min(layout.descriptorsPerBlock ?? Int.max, (SyntheticUDF.blockSize - 24) / width)
                var block = [UInt8](repeating: 0, count: SyntheticUDF.blockSize)
                var here: [[UInt8]]
                var next: Int?
                if rest.count > perBlock {
                    here = Array(rest.prefix(perBlock - 1))
                    rest = Array(rest.dropFirst(perBlock - 1))
                    let link = allocate()
                    next = link
                    here.append(
                        SyntheticUDF.allocation(
                            length: UInt32(SyntheticUDF.blockSize) | 3 << 30, block: UInt32(link), long: width == 16))
                } else {
                    here = rest
                    rest = []
                }
                let bytes = here.flatMap { $0 }
                SyntheticUDF.put32(&block, 20, UInt32(bytes.count))
                block.replaceSubrange(24..<24 + bytes.count, with: bytes)
                blocks[location] = SyntheticUDF.tagged(258, block, location: UInt32(location))
                guard let next else { break }
                location = next
            }
            return head.flatMap { $0 }
        }
    }

    static func allocation(length: UInt32, block: UInt32, long: Bool) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: long ? 16 : 8)
        put32(&bytes, 0, length)
        put32(&bytes, 4, block)
        return bytes
    }

    static func name(_ name: String, wide: Bool) -> [UInt8] {
        wide
            ? [16] + name.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
            : [8] + name.unicodeScalars.map { UInt8($0.value & 0xFF) }
    }

    static func identifierLength(_ name: [UInt8]) -> Int {
        (38 + name.count + 3) & ~3
    }

    static func identifier(_ characteristics: UInt8, name: [UInt8], location: Int, block: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: identifierLength(name))
        bytes[18] = characteristics
        bytes[19] = UInt8(name.count)
        put32(&bytes, 20, UInt32(blockSize))
        put32(&bytes, 24, UInt32(location))
        bytes.replaceSubrange(38..<38 + name.count, with: name)
        let tag = tagged(257, Array(bytes.prefix(16)) + [UInt8](repeating: 0, count: 0), location: UInt32(block))
        bytes.replaceSubrange(0..<16, with: tag.prefix(16))
        return bytes
    }

    // A descriptor tag with its checksum, for a block or a descriptor's first 16 bytes.
    public static func tagged(_ identifier: UInt16, _ block: [UInt8], location: UInt32) -> [UInt8] {
        var block = block
        put16(&block, 0, identifier)
        put16(&block, 2, 2)
        put32(&block, 12, location)
        block[4] = 0
        var sum: UInt8 = 0
        for index in 0..<16 where index != 4 {
            sum &+= block[index]
        }
        block[4] = sum
        return block
    }

    static func put16(_ bytes: inout [UInt8], _ offset: Int, _ value: UInt16) {
        bytes[offset] = UInt8(value & 0xFF)
        bytes[offset + 1] = UInt8(value >> 8)
    }

    static func put32(_ bytes: inout [UInt8], _ offset: Int, _ value: UInt32) {
        for index in 0..<4 {
            bytes[offset + index] = UInt8(value >> (8 * index) & 0xFF)
        }
    }

    static func put64(_ bytes: inout [UInt8], _ offset: Int, _ value: UInt64) {
        for index in 0..<8 {
            bytes[offset + index] = UInt8(value >> (8 * index) & 0xFF)
        }
    }
}

extension [UInt8] {
    // The bytes as UDFVolume reads an image: fewer at its end.
    public var udfRead: UDFVolume.Read {
        let bytes = self
        return { offset, count in
            guard offset < UInt64(bytes.count) else { return Data() }
            let start = Int(offset)
            return Data(bytes[start..<Swift.min(bytes.count, start + count)])
        }
    }
}
