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
    // A GUID as UEFI stores it: the first three fields little-endian.
    init(efi bytes: Data) {
        let b = [UInt8](bytes)
        self.init(
            uuid: (
                b[3], b[2], b[1], b[0], b[5], b[4], b[7], b[6], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]
            ))
    }

    var efi: Data {
        let b = withUnsafeBytes(of: uuid) { Array($0) }
        return Data([b[3], b[2], b[1], b[0], b[5], b[4], b[7], b[6]] + b[8...])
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
