import Foundation

// Decoded from bytes copied out of guest memory (VIRTIO 1.4, 5.7.6): bounds first, and nothing read twice.
public struct GPURequest: Equatable, Sendable {
    public var header: Header
    public var command: GPUCommand

    // virtio_gpu_ctrl_hdr: what a shorter request has of it, zero beyond.
    public struct Header: Equatable, Sendable {
        public static let size = 24

        public var type: UInt32
        public var flags: UInt32
        public var fence: UInt64
        public var context: UInt32
        public var ringIndex: UInt8

        public init(type: UInt32, flags: UInt32 = 0, fence: UInt64 = 0, context: UInt32 = 0, ringIndex: UInt8 = 0) {
            self.type = type
            self.flags = flags
            self.fence = fence
            self.context = context
            self.ringIndex = ringIndex
        }

        public init(_ bytes: Data) {
            let reader = Reader(bytes)
            type = reader.u32(0) ?? 0
            flags = reader.u32(4) ?? 0
            fence = reader.u64(8) ?? 0
            context = reader.u32(16) ?? 0
            ringIndex = reader.u8(20) ?? 0
        }

        public var isFenced: Bool { flags & GPUProtocol.fenceFlag != 0 }
        // A fence on one of the context's rings rather than the device's own timeline.
        public var isOnRing: Bool { isFenced && flags & GPUProtocol.ringFlag != 0 }
    }

    public init(header: Header, command: GPUCommand) {
        self.header = header
        self.command = command
    }

    // Throws `GPURequestError`, whose response is the reply's type.
    public init(_ bytes: Data) throws {
        guard bytes.count >= Header.size else { throw GPURequestError.shorterThanAHeader }
        header = Header(bytes)
        command = try GPUCommand(type: header.type, Reader(bytes))
    }
}

public enum GPURequestError: Error, Equatable, Sendable, CustomStringConvertible {
    case shorterThanAHeader
    case unknownCommand(UInt32)
    case truncated(UInt32)
    case invalid(UInt32, String)

    public var response: UInt32 {
        switch self {
        case .shorterThanAHeader, .unknownCommand: GPUResponse.unspecified
        case .truncated, .invalid: GPUResponse.invalidParameter
        }
    }

    public var description: String {
        switch self {
        case .shorterThanAHeader: "a request shorter than its header"
        case .unknownCommand(let type): String(format: "an unknown command 0x%04x", type)
        case .truncated(let type): String(format: "command 0x%04x shorter than its structure", type)
        case .invalid(let type, let reason): String(format: "command 0x%04x: %@", type, reason)
        }
    }
}

// virtio_gpu_rect.
public struct GPURectangle: Equatable, Sendable {
    public var x: UInt32
    public var y: UInt32
    public var width: UInt32
    public var height: UInt32

    public init(x: UInt32, y: UInt32, width: UInt32, height: UInt32) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    // Whether it is not empty and lies in a `width` by `height` area, without overflow.
    public func fits(width areaWidth: UInt32, height areaHeight: UInt32) -> Bool {
        width > 0 && height > 0 && UInt64(x) + UInt64(width) <= UInt64(areaWidth)
            && UInt64(y) + UInt64(height) <= UInt64(areaHeight)
    }

    // Whether the two share a pixel, without overflow.
    public func meets(_ other: GPURectangle) -> Bool {
        let (left, right) = (UInt64(x), UInt64(x) + UInt64(width))
        let (top, bottom) = (UInt64(y), UInt64(y) + UInt64(height))
        let (otherLeft, otherRight) = (UInt64(other.x), UInt64(other.x) + UInt64(other.width))
        let (otherTop, otherBottom) = (UInt64(other.y), UInt64(other.y) + UInt64(other.height))
        return left < otherRight && otherLeft < right && top < otherBottom && otherTop < bottom
    }
}

// virtio_gpu_box of the 3D transfers.
public struct GPUBox: Equatable, Sendable {
    public var x: UInt32
    public var y: UInt32
    public var z: UInt32
    public var width: UInt32
    public var height: UInt32
    public var depth: UInt32

    public init(x: UInt32, y: UInt32, z: UInt32, width: UInt32, height: UInt32, depth: UInt32) {
        self.x = x
        self.y = y
        self.z = z
        self.width = width
        self.height = height
        self.depth = depth
    }
}

// virtio_gpu_mem_entry: a guest physical range behind a resource.
public struct GPUMemoryEntry: Equatable, Sendable {
    public var address: UInt64
    public var length: UInt32

    public init(address: UInt64, length: UInt32) {
        self.address = address
        self.length = length
    }
}

// virtio_gpu_resource_create_3d, in gallium's terms.
public struct GPUResourceDescription: Equatable, Sendable {
    public var resource: UInt32
    public var target: UInt32
    public var format: UInt32
    public var bind: UInt32
    public var width: UInt32
    public var height: UInt32
    public var depth: UInt32
    public var arraySize: UInt32
    public var lastLevel: UInt32
    public var samples: UInt32
    public var flags: UInt32

    public init(
        resource: UInt32, target: UInt32, format: UInt32, bind: UInt32, width: UInt32, height: UInt32,
        depth: UInt32 = 1, arraySize: UInt32 = 1, lastLevel: UInt32 = 0, samples: UInt32 = 0, flags: UInt32 = 0
    ) {
        self.resource = resource
        self.target = target
        self.format = format
        self.bind = bind
        self.width = width
        self.height = height
        self.depth = depth
        self.arraySize = arraySize
        self.lastLevel = lastLevel
        self.samples = samples
        self.flags = flags
    }
}

// virtio_gpu_transfer_host_3d.
public struct GPUTransfer: Equatable, Sendable {
    public var box: GPUBox
    public var offset: UInt64
    public var resource: UInt32
    public var level: UInt32
    public var stride: UInt32
    public var layerStride: UInt32

    public init(box: GPUBox, offset: UInt64, resource: UInt32, level: UInt32, stride: UInt32, layerStride: UInt32) {
        self.box = box
        self.offset = offset
        self.resource = resource
        self.level = level
        self.stride = stride
        self.layerStride = layerStride
    }
}

// virtio_gpu_update_cursor, which MOVE_CURSOR shares.
public struct GPUCursor: Equatable, Sendable {
    public var scanout: UInt32
    public var x: Int32
    public var y: Int32
    public var resource: UInt32
    public var hotX: UInt32
    public var hotY: UInt32

    public init(scanout: UInt32, x: Int32, y: Int32, resource: UInt32, hotX: UInt32, hotY: UInt32) {
        self.scanout = scanout
        self.x = x
        self.y = y
        self.resource = resource
        self.hotX = hotX
        self.hotY = hotY
    }
}

// virtio_gpu_resource_create_blob without its entries.
public struct GPUBlob: Equatable, Sendable {
    // VIRTIO_GPU_BLOB_MEM_*: where its memory is.
    public enum Memory: UInt32, Sendable {
        case guest = 1
        case host3D = 2
        case host3DGuest = 3

        public var isHost: Bool { self != .guest }
        public var isGuest: Bool { self != .host3D }
    }

    // VIRTIO_GPU_BLOB_FLAG_*.
    public static let mappable: UInt32 = 1 << 0
    public static let shareable: UInt32 = 1 << 1
    public static let crossDevice: UInt32 = 1 << 2
    public static let knownFlags = mappable | shareable | crossDevice

    public var resource: UInt32
    public var memory: UInt32
    public var flags: UInt32
    // What the context's commands named the host memory, for HOST3D.
    public var id: UInt64
    public var size: UInt64

    public init(resource: UInt32, memory: UInt32, flags: UInt32, id: UInt64, size: UInt64) {
        self.resource = resource
        self.memory = memory
        self.flags = flags
        self.id = id
        self.size = size
    }

    // Host memory the guest asked to map into the host-visible region.
    public var isMappable: Bool {
        Memory(rawValue: memory)?.isHost == true && flags & Self.mappable != 0
    }
}

// virtio_gpu_set_scanout_blob.
public struct GPUScanoutBlob: Equatable, Sendable {
    public var rectangle: GPURectangle
    public var scanout: UInt32
    public var resource: UInt32
    public var width: UInt32
    public var height: UInt32
    public var format: UInt32
    public var strides: [UInt32]
    public var offsets: [UInt32]

    public init(
        rectangle: GPURectangle, scanout: UInt32, resource: UInt32, width: UInt32, height: UInt32, format: UInt32,
        strides: [UInt32], offsets: [UInt32]
    ) {
        self.rectangle = rectangle
        self.scanout = scanout
        self.resource = resource
        self.width = width
        self.height = height
        self.format = format
        self.strides = strides
        self.offsets = offsets
    }
}

public enum GPUCommand: Equatable, Sendable {
    case getDisplayInfo
    case resourceCreate2D(resource: UInt32, format: UInt32, width: UInt32, height: UInt32)
    case resourceUnref(resource: UInt32)
    case setScanout(GPURectangle, scanout: UInt32, resource: UInt32)
    case resourceFlush(GPURectangle, resource: UInt32)
    case transferToHost2D(GPURectangle, offset: UInt64, resource: UInt32)
    case attachBacking(resource: UInt32, entries: [GPUMemoryEntry])
    case detachBacking(resource: UInt32)
    case getCapsetInfo(index: UInt32)
    case getCapset(id: UInt32, version: UInt32)
    case getEDID(scanout: UInt32)
    // The entries back a blob with guest memory.
    case resourceCreateBlob(GPUBlob, entries: [GPUMemoryEntry])
    case setScanoutBlob(GPUScanoutBlob)
    case contextCreate(contextInit: UInt32, name: Data)
    case contextDestroy
    case contextAttachResource(resource: UInt32)
    case contextDetachResource(resource: UInt32)
    case resourceCreate3D(GPUResourceDescription)
    case transferToHost3D(GPUTransfer)
    case transferFromHost3D(GPUTransfer)
    // The command stream, a slice of the request's bytes.
    case submit3D(Data)
    // `offset` is from the start of the host-visible region.
    case resourceMapBlob(resource: UInt32, offset: UInt64)
    case resourceUnmapBlob(resource: UInt32)
    case updateCursor(GPUCursor)
    case moveCursor(GPUCursor)

    // Each command's structure, header included.
    static func size(of type: UInt32) -> Int? {
        switch type {
        case GPUProtocol.Command.getDisplayInfo, GPUProtocol.Command.contextDestroy: 24
        case GPUProtocol.Command.resourceCreate2D: 40
        case GPUProtocol.Command.resourceUnref, GPUProtocol.Command.attachBacking, GPUProtocol.Command.detachBacking,
            GPUProtocol.Command.getCapsetInfo, GPUProtocol.Command.getCapset, GPUProtocol.Command.getEDID,
            GPUProtocol.Command.contextAttachResource, GPUProtocol.Command.contextDetachResource,
            GPUProtocol.Command.submit3D, GPUProtocol.Command.resourceUnmapBlob:
            32
        case GPUProtocol.Command.resourceMapBlob: 40
        case GPUProtocol.Command.setScanout, GPUProtocol.Command.resourceFlush: 48
        case GPUProtocol.Command.transferToHost2D, GPUProtocol.Command.updateCursor, GPUProtocol.Command.moveCursor: 56
        case GPUProtocol.Command.resourceCreate3D, GPUProtocol.Command.transferToHost3D,
            GPUProtocol.Command.transferFromHost3D:
            72
        case GPUProtocol.Command.resourceCreateBlob: 56
        case GPUProtocol.Command.contextCreate, GPUProtocol.Command.setScanoutBlob: 96
        default: nil
        }
    }

    fileprivate init(type: UInt32, _ reader: Reader) throws {
        guard let size = Self.size(of: type) else { throw GPURequestError.unknownCommand(type) }
        guard reader.count >= size else { throw GPURequestError.truncated(type) }
        // Every read below lies within `size`, which the count covers.
        let word = { (offset: Int) in reader.u32(offset) ?? 0 }
        let rectangle = { (offset: Int) in
            GPURectangle(x: word(offset), y: word(offset + 4), width: word(offset + 8), height: word(offset + 12))
        }
        switch type {
        case GPUProtocol.Command.getDisplayInfo:
            self = .getDisplayInfo
        case GPUProtocol.Command.resourceCreate2D:
            self = .resourceCreate2D(resource: word(24), format: word(28), width: word(32), height: word(36))
        case GPUProtocol.Command.resourceUnref:
            self = .resourceUnref(resource: word(24))
        case GPUProtocol.Command.setScanout:
            self = .setScanout(rectangle(24), scanout: word(40), resource: word(44))
        case GPUProtocol.Command.resourceFlush:
            self = .resourceFlush(rectangle(24), resource: word(40))
        case GPUProtocol.Command.transferToHost2D:
            self = .transferToHost2D(rectangle(24), offset: reader.u64(40) ?? 0, resource: word(48))
        case GPUProtocol.Command.attachBacking:
            let count = Int(word(28))
            guard count > 0 else { throw GPURequestError.invalid(type, "0 backing entries") }
            self = .attachBacking(resource: word(24), entries: try Self.entries(count, at: 32, type: type, reader))
        case GPUProtocol.Command.detachBacking:
            self = .detachBacking(resource: word(24))
        case GPUProtocol.Command.getCapsetInfo:
            self = .getCapsetInfo(index: word(24))
        case GPUProtocol.Command.getCapset:
            self = .getCapset(id: word(24), version: word(28))
        case GPUProtocol.Command.getEDID:
            self = .getEDID(scanout: word(24))
        case GPUProtocol.Command.resourceCreateBlob:
            let blob = GPUBlob(
                resource: word(24), memory: word(28), flags: word(32), id: reader.u64(40) ?? 0,
                size: reader.u64(48) ?? 0)
            self = .resourceCreateBlob(blob, entries: try Self.entries(Int(word(36)), at: 56, type: type, reader))
        case GPUProtocol.Command.setScanoutBlob:
            self = .setScanoutBlob(
                GPUScanoutBlob(
                    rectangle: rectangle(24), scanout: word(40), resource: word(44), width: word(48),
                    height: word(52), format: word(56), strides: (0..<4).map { word(64 + $0 * 4) },
                    offsets: (0..<4).map { word(80 + $0 * 4) }))
        case GPUProtocol.Command.contextCreate:
            let length = Int(word(24))
            guard length <= GPUProtocol.largestContextName else {
                throw GPURequestError.invalid(type, "a name of \(length) bytes")
            }
            self = .contextCreate(contextInit: word(28), name: reader.slice(32, length))
        case GPUProtocol.Command.contextDestroy:
            self = .contextDestroy
        case GPUProtocol.Command.contextAttachResource:
            self = .contextAttachResource(resource: word(24))
        case GPUProtocol.Command.contextDetachResource:
            self = .contextDetachResource(resource: word(24))
        case GPUProtocol.Command.resourceCreate3D:
            self = .resourceCreate3D(
                GPUResourceDescription(
                    resource: word(24), target: word(28), format: word(32), bind: word(36), width: word(40),
                    height: word(44), depth: word(48), arraySize: word(52), lastLevel: word(56), samples: word(60),
                    flags: word(64)))
        case GPUProtocol.Command.transferToHost3D, GPUProtocol.Command.transferFromHost3D:
            let transfer = GPUTransfer(
                box: GPUBox(
                    x: word(24), y: word(28), z: word(32), width: word(36), height: word(40), depth: word(44)),
                offset: reader.u64(48) ?? 0, resource: word(56), level: word(60), stride: word(64),
                layerStride: word(68))
            self =
                type == GPUProtocol.Command.transferToHost3D
                ? .transferToHost3D(transfer) : .transferFromHost3D(transfer)
        case GPUProtocol.Command.submit3D:
            let length = Int(word(24))
            guard length % 4 == 0 else { throw GPURequestError.invalid(type, "a stream of \(length) bytes") }
            guard reader.count - 32 >= length else { throw GPURequestError.truncated(type) }
            self = .submit3D(reader.slice(32, length))
        case GPUProtocol.Command.resourceMapBlob:
            self = .resourceMapBlob(resource: word(24), offset: reader.u64(32) ?? 0)
        case GPUProtocol.Command.resourceUnmapBlob:
            self = .resourceUnmapBlob(resource: word(24))
        case GPUProtocol.Command.updateCursor, GPUProtocol.Command.moveCursor:
            let cursor = GPUCursor(
                scanout: word(24), x: Int32(bitPattern: word(28)), y: Int32(bitPattern: word(32)),
                resource: word(40), hotX: word(44), hotY: word(48))
            self = type == GPUProtocol.Command.updateCursor ? .updateCursor(cursor) : .moveCursor(cursor)
        default:
            throw GPURequestError.unknownCommand(type)
        }
    }

    // virtio_gpu_mem_entry structures from `offset`, as many as the request holds of the `count` it says.
    private static func entries(_ count: Int, at offset: Int, type: UInt32, _ reader: Reader) throws
        -> [GPUMemoryEntry]
    {
        guard count <= GPUProtocol.largestBacking else {
            throw GPURequestError.invalid(type, "\(count) backing entries")
        }
        guard reader.count >= offset + count * 16 else { throw GPURequestError.truncated(type) }
        return (0..<count).map { index in
            GPUMemoryEntry(
                address: reader.u64(offset + index * 16) ?? 0, length: reader.u32(offset + 8 + index * 16) ?? 0)
        }
    }
}

// Little-endian fields at offsets from the start of the request, whatever the data's own indices.
struct Reader {
    let bytes: Data

    init(_ bytes: Data) {
        self.bytes = bytes
    }

    var count: Int { bytes.count }

    func u8(_ offset: Int) -> UInt8? {
        offset >= 0 && offset < bytes.count ? bytes[bytes.startIndex + offset] : nil
    }

    func u32(_ offset: Int) -> UInt32? {
        load(UInt32.self, offset)
    }

    func u64(_ offset: Int) -> UInt64? {
        load(UInt64.self, offset)
    }

    // `length` bytes from `offset`, which the caller checked lie in the request.
    func slice(_ offset: Int, _ length: Int) -> Data {
        bytes[(bytes.startIndex + offset)..<(bytes.startIndex + offset + length)]
    }

    private func load<T: FixedWidthInteger>(_ type: T.Type, _ offset: Int) -> T? {
        guard offset >= 0, offset <= bytes.count - MemoryLayout<T>.size else { return nil }
        return bytes.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
}
