import Foundation

// The non-volatile UEFI variables of EDK2 in the flash image that holds them: a firmware volume whose first block is
// an authenticated variable store, as EDK2's VariableFormat.h and AuthenticatedVariableFormat.h lay it out. The
// firmware checks who may change a variable when one is set, not when it reads the store.
public struct FirmwareVariableStore: Hashable, Sendable {
    public struct Variable: Hashable, Sendable {
        public var name: String
        public var vendor: UUID
        public var attributes: UInt32
        public var data: Data
        // When a time-based authenticated variable was set, as an EFI_TIME; zeros for other variables.
        public var timestamp = Data(count: 16)

        public init(name: String, vendor: UUID, attributes: UInt32, data: Data, timestamp: Data = Data(count: 16)) {
            self.name = name
            self.vendor = vendor
            self.attributes = attributes
            self.data = data
            self.timestamp = timestamp
        }
    }

    public enum Attributes {
        public static let nonVolatile: UInt32 = 1 << 0
        public static let bootService: UInt32 = 1 << 1
        public static let runtime: UInt32 = 1 << 2
        public static let timeBasedAuthenticatedWrite: UInt32 = 1 << 5
    }

    public var variables: [Variable]
    // The flash image the variables came from; `image` writes them back into its store.
    private let template: Data
    private let store: Range<Int>

    private static let volumeSignature = Data("_FVH".utf8)
    private static let nonVolatileDataVolume = UUID(uuidString: "FFF12B8D-7696-4C8B-A985-2747075B4F50")
    private static let authenticatedStore = UUID(uuidString: "AAF32C78-947B-439A-A180-2E144EC37792")
    private static let storeHeaderSize = 28
    private static let variableHeaderSize = 60
    private static let variableStart: UInt16 = 0x55AA
    // A variable that was added and not deleted since.
    private static let added: UInt8 = 0x3F
    private static let formatted: UInt8 = 0x5A
    private static let healthy: UInt8 = 0xFE

    public init(image: Data) throws {
        let image = Data(image)
        guard image.count >= 64, image[40..<44] == Self.volumeSignature,
            UUID(efi: image[16..<32]) == Self.nonVolatileDataVolume
        else { throw FirmwareVariableStoreError.notAVariableVolume }
        let header = Int(image.little(UInt16.self, at: 48))
        guard image.count >= header + Self.storeHeaderSize,
            UUID(efi: image[header..<header + 16]) == Self.authenticatedStore,
            image[header + 20] == Self.formatted, image[header + 21] == Self.healthy
        else { throw FirmwareVariableStoreError.notAnAuthenticatedStore }
        let size = Int(image.little(UInt32.self, at: header + 16))
        guard size >= Self.storeHeaderSize, header + size <= image.count else {
            throw FirmwareVariableStoreError.notAnAuthenticatedStore
        }
        template = image
        store = header + Self.storeHeaderSize..<header + size

        var variables: [Variable] = []
        var offset = store.lowerBound
        while offset + Self.variableHeaderSize <= store.upperBound,
            image.little(UInt16.self, at: offset) == Self.variableStart
        {
            let nameSize = Int(image.little(UInt32.self, at: offset + 36))
            let dataSize = Int(image.little(UInt32.self, at: offset + 40))
            let name = offset + Self.variableHeaderSize
            guard nameSize >= 2, nameSize % 2 == 0, name + nameSize + dataSize <= store.upperBound else {
                throw FirmwareVariableStoreError.damaged(offset)
            }
            if image[offset + 2] == Self.added {
                let units = stride(from: name, to: name + nameSize - 2, by: 2).map { image.little(UInt16.self, at: $0) }
                variables.append(
                    Variable(
                        name: String(decoding: units, as: UTF16.self), vendor: UUID(efi: image[offset + 44..<name]),
                        attributes: image.little(UInt32.self, at: offset + 4),
                        data: image.subdata(in: name + nameSize..<name + nameSize + dataSize),
                        timestamp: image.subdata(in: offset + 16..<offset + 32)))
            }
            offset = (name + nameSize + dataSize + 3) & ~3
        }
        self.variables = variables
    }

    // The flash image with these variables alone in its store, each aligned to 4 bytes, and erased flash after them.
    public func image() throws -> Data {
        var contents = Data()
        for variable in variables {
            let name = (variable.name.utf16 + [0]).flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
            contents.append(little: Self.variableStart)
            contents.append(contentsOf: [Self.added, 0])
            contents.append(little: variable.attributes)
            contents.append(Data(count: 8))
            contents.append(variable.timestamp.prefix(16) + Data(count: max(0, 16 - variable.timestamp.count)))
            contents.append(little: UInt32(0))
            contents.append(little: UInt32(name.count))
            contents.append(little: UInt32(variable.data.count))
            contents.append(variable.vendor.efi)
            contents.append(contentsOf: name)
            contents.append(variable.data)
            contents.append(Data(repeating: 0xFF, count: (4 - contents.count % 4) % 4))
        }
        guard contents.count <= store.count else {
            throw FirmwareVariableStoreError.full(needed: contents.count, room: store.count)
        }
        var image = template
        image.replaceSubrange(store, with: contents + Data(repeating: 0xFF, count: store.count - contents.count))
        return image
    }

    public subscript(name: String, vendor: UUID) -> Variable? {
        variables.first { $0.name == name && $0.vendor == vendor }
    }

    // Sets a variable's value in the place it has, or adds the variable.
    public mutating func set(_ variable: Variable) {
        if let index = variables.firstIndex(where: { $0.name == variable.name && $0.vendor == variable.vendor }) {
            variables[index] = variable
        } else {
            variables.append(variable)
        }
    }
}

// Where a flash image's headers put the variables and EDK2's fault-tolerant write blocks, read from the headers alone,
// so that a damaged or guest-written store still gives it. A build of the code reads only a store laid out as its own
// template (ADR-0172).
extension FirmwareVariableStore {
    public struct Layout: Hashable, Sendable {
        public struct Blocks: Hashable, Sendable {
            public var count: UInt32
            public var length: UInt32

            public init(count: UInt32, length: UInt32) {
                self.count = count
                self.length = length
            }
        }

        // EDKII_WORKING_BLOCK_SIGNATURE_GUID's header right after the variable store.
        public struct WorkingBlock: Hashable, Sendable {
            public var offset: Int
            public var writeQueueSize: UInt64

            public init(offset: Int, writeQueueSize: UInt64) {
                self.offset = offset
                self.writeQueueSize = writeQueueSize
            }
        }

        public var fileSize: UInt64
        public var volumeLength: UInt64
        public var headerLength: Int
        public var blocks: [Blocks]
        public var storeOffset: Int
        public var storeSize: Int
        public var workingBlock: WorkingBlock?

        public init(
            fileSize: UInt64, volumeLength: UInt64, headerLength: Int, blocks: [Blocks], storeOffset: Int,
            storeSize: Int, workingBlock: WorkingBlock?
        ) {
            self.fileSize = fileSize
            self.volumeLength = volumeLength
            self.headerLength = headerLength
            self.blocks = blocks
            self.storeOffset = storeOffset
            self.storeSize = storeSize
            self.workingBlock = workingBlock
        }

        // The first field that differs from `other`, in words, or nil when the two are laid out alike.
        public func difference(from other: Layout) -> String? {
            if fileSize != other.fileSize { return "its file is \(fileSize) bytes, not \(other.fileSize)" }
            if volumeLength != other.volumeLength {
                return "its firmware volume is \(volumeLength) bytes, not \(other.volumeLength)"
            }
            if headerLength != other.headerLength {
                return "its volume header is \(headerLength) bytes, not \(other.headerLength)"
            }
            if blocks != other.blocks {
                return "its blocks are \(Self.spoken(blocks)), not \(Self.spoken(other.blocks))"
            }
            if storeOffset != other.storeOffset || storeSize != other.storeSize {
                return "its variable store is \(storeSize) bytes at \(storeOffset), not \(other.storeSize) at "
                    + "\(other.storeOffset)"
            }
            if workingBlock != other.workingBlock {
                return
                    "its fault-tolerant write area is \(Self.spoken(workingBlock)), not \(Self.spoken(other.workingBlock))"
            }
            return nil
        }

        private static func spoken(_ blocks: [Blocks]) -> String {
            blocks.map { "\($0.count) of \($0.length) bytes" }.joined(separator: ", ")
        }

        private static func spoken(_ block: WorkingBlock?) -> String {
            block.map { "at \($0.offset) with a \($0.writeQueueSize)-byte queue" } ?? "missing"
        }
    }

    private static let workingBlockSignature = UUID(uuidString: "9E58292B-7C68-497D-A0CE-6500FD9F1B95")
    // Far more than any flash volume's map; a longer one is no EDK2 header.
    private static let maximumBlockEntries = 64

    // `head` is the file's first bytes, the whole file or enough to hold its headers; `fileSize` its length.
    public static func layout(of head: Data, fileSize: UInt64) throws -> Layout {
        let head = Data(head)
        guard head.count >= 64, head[40..<44] == volumeSignature, UUID(efi: head[16..<32]) == nonVolatileDataVolume
        else { throw FirmwareVariableStoreError.notAVariableVolume }
        let volumeLength = head.little(UInt64.self, at: 32)
        let headerLength = Int(head.little(UInt16.self, at: 48))
        var blocks: [Layout.Blocks] = []
        var entry = 56
        while true {
            guard entry + 8 <= headerLength, entry + 8 <= head.count, blocks.count < maximumBlockEntries else {
                throw FirmwareVariableStoreError.notAVariableVolume
            }
            let count = head.little(UInt32.self, at: entry)
            let length = head.little(UInt32.self, at: entry + 4)
            if count == 0, length == 0 { break }
            blocks.append(Layout.Blocks(count: count, length: length))
            entry += 8
        }
        guard head.count >= headerLength + storeHeaderSize,
            UUID(efi: head[headerLength..<headerLength + 16]) == authenticatedStore
        else { throw FirmwareVariableStoreError.notAnAuthenticatedStore }
        let storeSize = Int(head.little(UInt32.self, at: headerLength + 16))
        guard storeSize >= storeHeaderSize, UInt64(headerLength) + UInt64(storeSize) <= fileSize else {
            throw FirmwareVariableStoreError.notAnAuthenticatedStore
        }
        var workingBlock: Layout.WorkingBlock?
        let working = headerLength + storeSize
        if working + 32 <= head.count, UUID(efi: head[working..<working + 16]) == workingBlockSignature {
            workingBlock = Layout.WorkingBlock(
                offset: working, writeQueueSize: head.little(UInt64.self, at: working + 24))
        }
        return Layout(
            fileSize: fileSize, volumeLength: volumeLength, headerLength: headerLength, blocks: blocks,
            storeOffset: headerLength, storeSize: storeSize, workingBlock: workingBlock)
    }

    // Enough of a file for `layout(of:fileSize:)`: the headers, the store's and the working block's.
    public static let layoutHead = 1 << 20
}

public enum FirmwareVariableStoreError: Error, Equatable, Sendable {
    case notAVariableVolume
    case notAnAuthenticatedStore
    case damaged(Int)
    case full(needed: Int, room: Int)
}

extension FirmwareVariableStoreError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .notAVariableVolume: "The file is not a firmware volume for UEFI variables."
        case .notAnAuthenticatedStore: "The firmware volume has no healthy authenticated variable store."
        case .damaged(let offset): "The variable at offset \(offset) of the store is damaged."
        case .full(let needed, let room): "The variables need \(needed) bytes, and the store has \(room)."
        }
    }
}

extension UUID {
    // A GUID as UEFI stores it, in SMBIOS's order of the system UUID; every caller hands 16 bytes.
    init(efi bytes: Data) {
        self = UUID(mixedEndianBytes: [UInt8](bytes)) ?? UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    }

    var efi: Data {
        Data(mixedEndianBytes)
    }
}

extension Data {
    func little<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        var value: T = 0
        for index in (0..<MemoryLayout<T>.size).reversed() {
            value = value << 8 | T(self[startIndex + offset + index])
        }
        return value
    }

    mutating func append<T: FixedWidthInteger>(little value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
