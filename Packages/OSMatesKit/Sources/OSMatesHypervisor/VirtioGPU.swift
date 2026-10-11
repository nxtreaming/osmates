import CoreGraphics
import Foundation

// A virtio GPU in 2D mode (VIRTIO 1.3, 5.7, whose section numbers these are) with one scanout and EDID, without
// VGA compatibility, beside the ramfb the firmware draws on (ADR-0030). Its resources live in the host, and the
// guest's backing pages reach them by TRANSFER_TO_HOST_2D.
final class VirtioGPU: VirtioPCIFunction, @unchecked Sendable {
    // `resources`, `scanout`, `cursor` and `frames` are guarded by `deviceLock`.
    static let edidFeature: UInt64 = 1 << 1
    // Host memory all resources may take together.
    static let resourceLimit = 256 << 20
    // A request's readable part: an ATTACH_BACKING of a 8K framebuffer in 4 KiB pages fits.
    private static let requestLimit = 1 << 20

    private let width: Int
    private let height: Int
    private let presented: @Sendable () -> Void
    private var resources: [UInt32: Resource] = [:]
    private var scanout: (resource: UInt32, rectangle: Rectangle)?
    private var cursor: Cursor?
    // Counts the flushes, so that a view knows when there is something new to show.
    private(set) var frames = 0

    private struct Resource {
        var format: UInt32
        var width: Int
        var height: Int
        var pixels: Data
        var backing: [(address: UInt64, length: Int)]?
    }

    private struct Rectangle {
        var x: Int
        var y: Int
        var width: Int
        var height: Int

        init(x: Int, y: Int, width: Int, height: Int) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }

        init(_ request: Data, at offset: Int) {
            x = Int(request.le(UInt32.self, at: offset))
            y = Int(request.le(UInt32.self, at: offset + 4))
            width = Int(request.le(UInt32.self, at: offset + 8))
            height = Int(request.le(UInt32.self, at: offset + 12))
        }

        func fits(_ resource: Resource) -> Bool {
            x >= 0 && y >= 0 && width > 0 && height > 0 && x + width <= resource.width && y + height <= resource.height
        }
    }

    private struct Cursor {
        var image: CGImage?
        var x: Int
        var y: Int
    }

    private enum Command {
        static let getDisplayInfo: UInt32 = 0x0100
        static let resourceCreate2D: UInt32 = 0x0101
        static let resourceUnref: UInt32 = 0x0102
        static let setScanout: UInt32 = 0x0103
        static let resourceFlush: UInt32 = 0x0104
        static let transferToHost2D: UInt32 = 0x0105
        static let attachBacking: UInt32 = 0x0106
        static let detachBacking: UInt32 = 0x0107
        static let getEDID: UInt32 = 0x010A
        static let updateCursor: UInt32 = 0x0300
        static let moveCursor: UInt32 = 0x0301
    }

    private enum Response {
        static let noData: UInt32 = 0x1100
        static let displayInfo: UInt32 = 0x1101
        static let edid: UInt32 = 0x1104
        static let unspecified: UInt32 = 0x1200
        static let outOfMemory: UInt32 = 0x1201
        static let invalidScanout: UInt32 = 0x1202
        static let invalidResource: UInt32 = 0x1203
        static let invalidParameter: UInt32 = 0x1205
    }

    // The scanout's preferred size, which the guest learns from GET_DISPLAY_INFO and the EDID. `presented` is called
    // when the driver sets the scanout up or flushes to it, with `deviceLock` held.
    init(
        memory: GuestMemory, width: Int, height: Int, presented: @escaping @Sendable () -> Void = {},
        interruptLine: @escaping @Sendable (Bool) -> Void, sendMessage: @escaping @Sendable (UInt64, UInt32) -> Void
    ) {
        self.width = width
        self.height = height
        self.presented = presented
        super.init(
            memory: memory, deviceType: 16, classCode: 0x03_8000, features: Self.edidFeature, queueSizes: [256, 256],
            interruptLine: interruptLine, sendMessage: sendMessage)
    }

    // MARK: - Configuration (5.7.4)

    override func readDeviceSpecific(at offset: UInt64, width: Int) -> UInt64 {
        // No events, one scanout, no capability sets.
        offset == 8 ? 1 : 0
    }

    override func resetDeviceSpecific() {
        resources = [:]
        scanout = nil
        cursor = nil
        frames += 1
    }

    // MARK: - Queues

    override func process(queue index: Int) {
        let chains: [Virtqueue.Chain]
        do {
            chains = try queues[index].takeAvailable(from: memory)
        } catch {
            // A driver that describes a chain wrongly gets a device that needs a reset (2.1.2).
            needsReset()
            return
        }
        for chain in chains {
            let request = Virtqueue.read(chain, from: memory, limit: Self.requestLimit)
            let reply = request.count >= 24 ? handle(request) : header(Response.unspecified, for: request)
            complete(chain, written: Virtqueue.write(reply, into: chain, of: memory), on: index)
        }
    }

    // The response's header copies the request's fence (5.7.6.7): the device finishes each command before it returns it.
    private func header(_ type: UInt32, for request: Data) -> Data {
        var reply = Data(AML.bytes(type))
        let flags = request.count >= 16 ? request.le(UInt32.self, at: 4) & 1 : 0
        reply.append(contentsOf: AML.bytes(flags))
        reply.append(contentsOf: AML.bytes(flags != 0 ? request.le(UInt64.self, at: 8) : 0))
        reply.append(Data(count: 8))
        return reply
    }

    private func handle(_ request: Data) -> Data {
        let type = request.le(UInt32.self, at: 0)
        func word(_ offset: Int) -> UInt32? {
            request.count >= offset + 4 ? request.le(UInt32.self, at: offset) : nil
        }
        switch type {
        case Command.getDisplayInfo:
            var reply = header(Response.displayInfo, for: request)
            reply.append(contentsOf: AML.bytes(UInt32(0)) + AML.bytes(UInt32(0)))
            reply.append(contentsOf: AML.bytes(UInt32(width)) + AML.bytes(UInt32(height)))
            reply.append(contentsOf: AML.bytes(UInt32(1)) + AML.bytes(UInt32(0)))
            reply.append(Data(count: 24 * 15))
            return reply
        case Command.getEDID:
            guard let scanoutID = word(24) else { return header(Response.invalidParameter, for: request) }
            guard scanoutID == 0 else { return header(Response.invalidScanout, for: request) }
            let edid = EDID(width: width, height: height).bytes
            var reply = header(Response.edid, for: request)
            reply.append(contentsOf: AML.bytes(UInt32(edid.count)) + AML.bytes(UInt32(0)))
            reply.append(contentsOf: edid + [UInt8](repeating: 0, count: 1024 - edid.count))
            return reply
        case Command.resourceCreate2D:
            guard let id = word(24), let format = word(28), let width = word(32), let height = word(36) else {
                return header(Response.invalidParameter, for: request)
            }
            return header(create(id: id, format: format, width: Int(width), height: Int(height)), for: request)
        case Command.resourceUnref:
            guard let id = word(24), resources.removeValue(forKey: id) != nil else {
                return header(Response.invalidResource, for: request)
            }
            if scanout?.resource == id { scanout = nil }
            return header(Response.noData, for: request)
        case Command.setScanout:
            guard request.count >= 48 else { return header(Response.invalidParameter, for: request) }
            return header(setScanout(request), for: request)
        case Command.resourceFlush:
            guard let id = word(40), resources[id] != nil else { return header(Response.invalidResource, for: request) }
            if scanout?.resource == id {
                frames += 1
                presented()
            }
            return header(Response.noData, for: request)
        case Command.transferToHost2D:
            guard request.count >= 56 else { return header(Response.invalidParameter, for: request) }
            return header(transfer(request), for: request)
        case Command.attachBacking:
            guard let id = word(24), let count = word(28) else {
                return header(Response.invalidParameter, for: request)
            }
            return header(attach(id: id, entries: Int(count), in: request), for: request)
        case Command.detachBacking:
            guard let id = word(24), resources[id] != nil else { return header(Response.invalidResource, for: request) }
            resources[id]?.backing = nil
            return header(Response.noData, for: request)
        case Command.updateCursor, Command.moveCursor:
            guard request.count >= 56 else { return header(Response.invalidParameter, for: request) }
            updateCursor(request, shape: type == Command.updateCursor)
            return header(Response.noData, for: request)
        default:
            return header(Response.unspecified, for: request)
        }
    }

    // MARK: - Commands

    private func create(id: UInt32, format: UInt32, width: Int, height: Int) -> UInt32 {
        guard id != 0, resources[id] == nil else { return Response.invalidResource }
        guard Self.bitmapInfo(format, alpha: false) != nil, width > 0, height > 0 else {
            return Response.invalidParameter
        }
        let size = width * height * 4
        let used = resources.values.reduce(0) { $0 + $1.pixels.count }
        guard size <= Self.resourceLimit - used else { return Response.outOfMemory }
        resources[id] = Resource(format: format, width: width, height: height, pixels: Data(count: size))
        return Response.noData
    }

    private func setScanout(_ request: Data) -> UInt32 {
        let rectangle = Rectangle(request, at: 24)
        let scanoutID = request.le(UInt32.self, at: 40)
        let id = request.le(UInt32.self, at: 44)
        guard scanoutID == 0 else { return Response.invalidScanout }
        guard id != 0 else {
            scanout = nil
            frames += 1
            return Response.noData
        }
        guard let resource = resources[id] else { return Response.invalidResource }
        guard rectangle.fits(resource) else { return Response.invalidParameter }
        scanout = (id, rectangle)
        frames += 1
        presented()
        return Response.noData
    }

    // As QEMU does it: the backing has the resource's layout, and `offset` is where the rectangle starts in it.
    private func transfer(_ request: Data) -> UInt32 {
        let rectangle = Rectangle(request, at: 24)
        let offset = Int(clamping: request.le(UInt64.self, at: 40))
        let id = request.le(UInt32.self, at: 48)
        guard var resource = resources[id] else { return Response.invalidResource }
        guard let backing = resource.backing else { return Response.unspecified }
        guard rectangle.fits(resource) else { return Response.invalidParameter }
        let stride = resource.width * 4
        let rowLength = rectangle.width * 4
        let copied = resource.pixels.withUnsafeMutableBytes { pixels -> Bool in
            guard let base = pixels.baseAddress else { return false }
            if rectangle.x == 0, rectangle.width == resource.width {
                let length = min(rectangle.height * stride, pixels.count - offset)
                return length > 0 && gather(backing, at: offset, count: length, into: base + offset)
            }
            for row in 0..<rectangle.height {
                let destination = (rectangle.y + row) * stride + rectangle.x * 4
                guard gather(backing, at: offset + row * stride, count: rowLength, into: base + destination) else {
                    return false
                }
            }
            return true
        }
        resources[id] = resource
        return copied ? Response.noData : Response.invalidParameter
    }

    // Copies `count` bytes from the backing's byte `offset` on.
    private func gather(
        _ backing: [(address: UInt64, length: Int)], at offset: Int, count: Int,
        into destination: UnsafeMutableRawPointer
    ) -> Bool {
        var position = 0
        var copied = 0
        for entry in backing where copied < count {
            let start = max(offset + copied, position)
            if start < position + entry.length {
                let length = min(position + entry.length - start, count - copied)
                guard let source = memory.host(entry.address + UInt64(start - position), count: length) else {
                    return false
                }
                (destination + copied).copyMemory(from: source, byteCount: length)
                copied += length
            }
            position += entry.length
        }
        return copied == count
    }

    private func attach(id: UInt32, entries count: Int, in request: Data) -> UInt32 {
        guard resources[id] != nil else { return Response.invalidResource }
        guard resources[id]?.backing == nil else { return Response.unspecified }
        guard count > 0, request.count >= 32 + count * 16 else { return Response.invalidParameter }
        var backing: [(address: UInt64, length: Int)] = []
        for index in 0..<count {
            let address = request.le(UInt64.self, at: 32 + index * 16)
            let length = Int(request.le(UInt32.self, at: 40 + index * 16))
            guard memory.host(address, count: length) != nil else { return Response.invalidParameter }
            backing.append((address, length))
        }
        resources[id]?.backing = backing
        return Response.noData
    }

    // The cursor is a 64 by 64 resource the guest filled before (5.7.6.6); resource 0 hides it.
    private func updateCursor(_ request: Data, shape: Bool) {
        let x = Int(Int32(bitPattern: request.le(UInt32.self, at: 28)))
        let y = Int(Int32(bitPattern: request.le(UInt32.self, at: 32)))
        guard shape else {
            cursor?.x = x
            cursor?.y = y
            frames += 1
            return
        }
        let id = request.le(UInt32.self, at: 40)
        let image = resources[id].flatMap {
            Self.image(of: $0, in: Rectangle(x: 0, y: 0, width: $0.width, height: $0.height), alpha: true)
        }
        cursor = image.map { Cursor(image: $0, x: x, y: y) }
        frames += 1
    }

    // MARK: - Display

    // What the scanout shows, with the cursor drawn on it; nil until the guest's driver sets the scanout up.
    func image() -> CGImage? {
        let (frame, pointer) = deviceLock.withLock { () -> (CGImage?, Cursor?) in
            guard let scanout, let resource = resources[scanout.resource] else { return (nil, nil) }
            return (Self.image(of: resource, in: scanout.rectangle, alpha: false), cursor)
        }
        guard let frame else { return nil }
        guard let pointer, let shape = pointer.image,
            let context = CGContext(
                data: nil, width: frame.width, height: frame.height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)
        else { return frame }
        context.draw(frame, in: CGRect(x: 0, y: 0, width: frame.width, height: frame.height))
        // The position is the shape's top left corner, as Linux and Windows drivers send it; Core Graphics counts
        // rows from the bottom.
        let origin = CGPoint(x: pointer.x, y: frame.height - pointer.y - shape.height)
        context.draw(shape, in: CGRect(origin: origin, size: CGSize(width: shape.width, height: shape.height)))
        return context.makeImage() ?? frame
    }

    var size: (width: Int, height: Int)? {
        deviceLock.withLock { scanout.map { ($0.rectangle.width, $0.rectangle.height) } }
    }

    var frameCount: Int { deviceLock.withLock { frames } }

    private static func image(of resource: Resource, in rectangle: Rectangle, alpha: Bool) -> CGImage? {
        guard let info = bitmapInfo(resource.format, alpha: alpha) else { return nil }
        let stride = resource.width * 4
        let start = rectangle.y * stride + rectangle.x * 4
        let length = (rectangle.height - 1) * stride + rectangle.width * 4
        guard start + length <= resource.pixels.count,
            let provider = CGDataProvider(data: resource.pixels.subdata(in: start..<start + length) as CFData)
        else { return nil }
        return CGImage(
            width: rectangle.width, height: rectangle.height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: stride,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(), bitmapInfo: info,
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    // The formats of 5.7.6.8, by the order of their bytes in memory. A scanout's alpha is ignored; a cursor's is not.
    private static func bitmapInfo(_ format: UInt32, alpha: Bool) -> CGBitmapInfo? {
        let little = CGBitmapInfo.byteOrder32Little.rawValue
        let big = CGBitmapInfo.byteOrder32Big.rawValue
        let first = (alpha ? CGImageAlphaInfo.premultipliedFirst : .noneSkipFirst).rawValue
        let last = (alpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue
        switch format {
        case 1: return CGBitmapInfo(rawValue: little | first)
        case 2: return CGBitmapInfo(rawValue: little | CGImageAlphaInfo.noneSkipFirst.rawValue)
        case 3: return CGBitmapInfo(rawValue: big | first)
        case 4: return CGBitmapInfo(rawValue: big | CGImageAlphaInfo.noneSkipFirst.rawValue)
        case 67: return CGBitmapInfo(rawValue: big | last)
        case 68: return CGBitmapInfo(rawValue: little | CGImageAlphaInfo.noneSkipLast.rawValue)
        case 121: return CGBitmapInfo(rawValue: little | last)
        case 134: return CGBitmapInfo(rawValue: big | CGImageAlphaInfo.noneSkipLast.rawValue)
        default: return nil
        }
    }
}

extension Data {
    // A little-endian integer at a byte offset from the start, whatever the data's own indices.
    func le<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
}
