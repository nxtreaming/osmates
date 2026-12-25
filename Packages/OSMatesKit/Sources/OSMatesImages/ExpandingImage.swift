import Foundation
import OSMatesDomain

// An expanding image of a .hdd folder by QEMU's interop document of the format and its block driver, from an untrusted
// file within the bounds of ADR-0117: its header and its block allocation table.
final class ExpandingImage {
    static let magic = Array("WithoutFreeSpace".utf8)
    static let extendedMagic = Array("WithouFreSpacExt".utf8)
    static let headerSize = 64
    static let largestTable: UInt64 = 32 << 20
    static let largestCluster: UInt32 = 131_072
    // in_use: closed, open, and 0 for images older than the field.
    static let closed: UInt32 = 0x312E_3276
    static let open: UInt32 = 0x746F_6E59

    let name: String
    let size: UInt64
    // Sectors in a cluster.
    let clusterSectors: UInt32
    let isOpen: Bool
    private let input: ImageInput
    // Each cluster's place in the file in `unit`s, 0 for none.
    private let table: [UInt32]
    private let unit: UInt64

    var clusterBytes: UInt64 { UInt64(clusterSectors) * 512 }

    static func isExpanding(_ head: Data) -> Bool {
        let bytes = Array(head.prefix(16))
        return bytes == magic || bytes == extendedMagic
    }

    init(_ input: ImageInput, name: String) throws(ImportProblem) {
        self.input = input
        self.name = name
        let header: [UInt8]
        do {
            header = [UInt8](try input.read(exactly: Self.headerSize, at: 0))
        } catch {
            throw .malformed(.expandingHeader)
        }
        let magic = Array(header[0..<16])
        let extended = magic == Self.extendedMagic
        guard magic == Self.magic || extended, LittleEndian.read32(header, 16) == 2 else {
            throw .malformed(.expandingHeader)
        }
        let tracks = LittleEndian.read32(header, 28)
        let entries = UInt64(LittleEndian.read32(header, 32))
        let sectors = LittleEndian.read64(header, 36)
        let inUse = LittleEndian.read32(header, 44)
        let dataOffset = UInt64(LittleEndian.read32(header, 48))
        let flags = LittleEndian.read32(header, 52)
        guard (1...Self.largestCluster).contains(tracks) else { throw .malformed(.expandingHeader) }
        guard [0, Self.closed, Self.open].contains(inUse) else { throw .malformed(.expandingHeader) }
        let (size, overflow) = sectors.multipliedReportingOverflow(by: 512)
        guard !overflow, size <= SparseFileWriter.largestDisk else { throw .tooLarge(overflow ? .max : size) }
        guard size > 0 else { throw .malformed(.diskSize) }
        // At least the entries the size needs; only those are read.
        let needed = (sectors + UInt64(tracks) - 1) / UInt64(tracks)
        guard entries >= needed, entries * 4 <= Self.largestTable else { throw .malformed(.bat) }
        let tableEnd = UInt64(Self.headerSize) + entries * 4
        // Entries count sectors under the first magic and clusters under the extended one.
        let unit: UInt64 = extended ? UInt64(tracks) * 512 : 512
        // Where the data starts: data_off, or for an image without one, after the table, rounded up to a sector, or
        // to a cluster for the extended magic.
        let dataStart: UInt64
        if dataOffset != 0 {
            dataStart = dataOffset * 512
            guard dataStart >= tableEnd, !extended || dataOffset % UInt64(tracks) == 0 else { throw .malformed(.bat) }
        } else {
            dataStart = (tableEnd + unit - 1) / unit * unit
        }
        var table = [UInt32](repeating: 0, count: Int(needed))
        // The Empty flag reads every cluster as unallocated.
        if flags & 1 == 0 {
            let bytes: [UInt8]
            do {
                bytes = [UInt8](try input.read(exactly: Int(needed) * 4, at: UInt64(Self.headerSize)))
            } catch {
                throw .malformed(.bat)
            }
            for index in 0..<Int(needed) {
                let entry = LittleEndian.read32(bytes, index * 4)
                guard entry != 0 else { continue }
                let offset = UInt64(entry) * unit
                guard offset >= dataStart, offset < input.size else { throw .malformed(.bat) }
                table[index] = entry
            }
        }
        self.size = size
        clusterSectors = tracks
        isOpen = inUse == Self.open
        self.table = table
        self.unit = unit
    }

    // The file offset of the cluster that holds guest byte `offset`, nil when it is not allocated.
    func cluster(at offset: UInt64) -> UInt64? {
        let index = Int(offset / clusterBytes)
        guard index < table.count, table[index] != 0 else { return nil }
        return UInt64(table[index]) * unit
    }

    // Bytes of an allocated cluster, zeros past the file's end, as QEMU's file driver pads them.
    func read(cluster start: UInt64, at inCluster: UInt64, count: Int) throws(ImportProblem) -> Data {
        var bytes: Data
        do {
            bytes = try input.read(at: start + inCluster, count: count)
        } catch {
            throw .malformed(.bat)
        }
        if bytes.count < count {
            bytes.append(Data(count: count - bytes.count))
        }
        return bytes
    }

    var tableBytes: Int { table.count * 4 }

    // The first run of allocated clusters that ends after `offset`.
    func nextAllocated(from offset: UInt64) -> Range<UInt64>? {
        guard offset < size else { return nil }
        guard let first = table[Int(offset / clusterBytes)...].firstIndex(where: { $0 != 0 }) else { return nil }
        let end = table[first...].firstIndex(of: 0) ?? table.count
        return UInt64(first) * clusterBytes..<min(UInt64(end) * clusterBytes, size)
    }
}

// A .hdd folder's chain, top first: a cluster comes from the topmost image that has it, and a plain image, only the
// root, has every one.
final class ExpandingDisk: VirtualDisk {
    enum Layer {
        case expanding(ExpandingImage)
        case plain(ImageInput, name: String)
    }

    let layers: [Layer]
    let size: UInt64

    var snapshotsBelow: Int { layers.count - 1 }
    var format: ImportFormat {
        if layers.count == 1, case .plain = layers[0] { return .hddPlain }
        return .hddExpanding
    }

    var sparseOnly: Bool {
        layers.allSatisfy { if case .expanding = $0 { true } else { false } }
    }

    var openImage: String? {
        for case .expanding(let image) in layers where image.isOpen { return image.name }
        return nil
    }

    init(layers: [Layer], size: UInt64) {
        self.layers = layers
        self.size = size
    }

    convenience init(_ descriptor: DiskDescriptorXML, folder: String, files: NamedFiles) throws(ImportProblem) {
        var layers: [Layer] = []
        for (index, image) in descriptor.chain.enumerated() {
            let name = folder.isEmpty ? image.file : "\(folder)/\(image.file)"
            guard let input = files.input(name) else { throw .missingFile(name) }
            switch image.type {
            case .plain:
                guard index == descriptor.chain.count - 1 else { throw .malformed(.diskDescriptor) }
                guard input.size >= descriptor.size else { throw .malformed(.diskDescriptor) }
                layers.append(.plain(input, name: name))
            case .expanding:
                let expanding = try ExpandingImage(input, name: name)
                guard files.holds(tableBytes: expanding.tableBytes) else { throw .malformed(.bat) }
                guard expanding.clusterSectors == descriptor.blockSize, expanding.size == descriptor.size else {
                    throw .malformed(.diskDescriptor)
                }
                layers.append(.expanding(expanding))
            }
        }
        self.init(layers: layers, size: descriptor.size)
    }

    func read(at offset: UInt64, count: Int) throws -> Data {
        var result = Data(capacity: count)
        var position = offset
        let end = offset + UInt64(count)
        while position < end {
            guard position < size else {
                result.append(Data(count: Int(end - position)))
                break
            }
            var stop = end
            var piece: Data?
            for layer in layers {
                switch layer {
                case .expanding(let image):
                    let clusterStart = position / image.clusterBytes * image.clusterBytes
                    stop = min(stop, clusterStart + image.clusterBytes)
                    if let cluster = image.cluster(at: position) {
                        piece = try image.read(
                            cluster: cluster, at: position - clusterStart, count: Int(min(stop, size) - position))
                    }
                case .plain(let input, _):
                    let length = Int(min(stop, size) - position)
                    var bytes = try input.read(at: position, count: length)
                    if bytes.count < length {
                        bytes.append(Data(count: length - bytes.count))
                    }
                    piece = bytes
                }
                if piece != nil { break }
            }
            let length = Int(min(stop, size) - position)
            result.append(piece ?? Data(count: length))
            position += UInt64(length)
        }
        return result
    }

    func forEachAllocatedRange(_ body: (Range<UInt64>) throws -> Void) throws {
        try Ranges.union(
            of: layers.count,
            next: { index, offset in
                switch layers[index] {
                case .expanding(let image): return image.nextAllocated(from: offset)
                case .plain(let input, _):
                    guard let extent = input.nextExtent(from: offset), extent.lowerBound < size else { return nil }
                    return extent.clamped(to: 0..<size)
                }
            }, body: body)
    }
}
