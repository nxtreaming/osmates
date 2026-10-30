import CoreGraphics
import Foundation
import Synchronization
import os

// A virtio GPU in 2D mode (VIRTIO 1.3, 5.7, whose section numbers these are) with one scanout and EDID, without
// VGA compatibility, beside the ramfb the firmware draws on (ADR-0030). Its resources live in the host, and the
// guest's backing pages reach them by TRANSFER_TO_HOST_2D. A doorbell only schedules the queues' work, which runs in
// order on a queue of the device's own with `deviceLock` held. The host changes the scanout's preferred size while
// the machine runs, with a display event (ADR-0044).
final class VirtioGPU: VirtioPCIFunction, StatefulDevice, @unchecked Sendable {
    // `preferred`, `served`, `events`, `change`, `resources`, `scanout`, `scanoutDrawn`, `cursor` and `frames` are
    // guarded by `deviceLock`; `isScheduled` guards itself.
    static let edidFeature: UInt64 = 1 << 1
    // Host memory all resources may take together.
    static let resourceLimit = 256 << 20
    // A resource's width or height at most, checked before their product.
    static let largestSide = 1 << 14
    // A request's readable part: an ATTACH_BACKING of a 8K framebuffer in 4 KiB pages fits.
    private static let requestLimit = 1 << 20
    // viogpudo gives its framebuffers as much memory as BAR 0 has, at each start: one of 4088 x 4095 fits.
    static let barSize: UInt64 = 64 << 20
    // VIRTIO_GPU_EVENT_DISPLAY.
    static let displayEvent: UInt32 = 1

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")

    // What became of a new preferred size.
    enum ChangeState: Equatable, Sendable {
        // The display event is set, and the driver was told.
        case announced
        // The driver cleared the event after GET_DISPLAY_INFO answered with the size.
        case acknowledged
        // The driver takes the size when it starts next.
        case pending(String)
        case failed(String)
    }

    private struct Change {
        var number: Int
        var width: Int
        var height: Int
        var isServed = false
        var state = ChangeState.announced
    }

    private var preferred: (width: Int, height: Int)
    // What GET_DISPLAY_INFO last answered since the driver started.
    private var served: (width: Int, height: Int)?
    private var events: UInt32 = 0
    private var change: Change?
    private var changes = 0
    private let presented: @Sendable (_ width: Int, _ height: Int, _ isDrawn: Bool) -> Void
    private let changed: @Sendable () -> Void
    private let work = DispatchQueue(label: "com.osmates.hypervisor.virtio-gpu")
    private let isScheduled = Mutex(false)
    private var resources: [UInt32: Resource] = [:]
    private var scanout: (resource: UInt32, rectangle: Rectangle)?
    // Whether a flush to the scanout showed anything but black since the driver set it up on its resource.
    private var scanoutDrawn = false
    private var cursor: Cursor?
    // Counts the flushes, so that a view knows when there is something new to show.
    private(set) var frames = 0 {
        didSet { changed() }
    }

    private struct Resource {
        var format: UInt32
        var width: Int
        var height: Int
        var pixels: Data
        var backing: Backing?
    }

    // The guest memory behind a resource, in order, with the byte of the resource each entry starts at. viogpudo gives
    // every framebuffer its whole BAR-sized block, 16,384 pages, and sends a rectangle row by row.
    private struct Backing {
        var entries: [(address: UInt64, length: Int)] = []
        var starts: [Int] = []

        mutating func append(address: UInt64, length: Int) {
            guard length > 0 else { return }
            starts.append((starts.last ?? 0) + (entries.last?.length ?? 0))
            entries.append((address, length))
        }

        // The entry that holds byte `offset`, or nil past the end.
        func entry(holding offset: Int) -> Int? {
            var low = 0
            var high = starts.count
            while low < high {
                let middle = (low + high) / 2
                if starts[middle] <= offset {
                    low = middle + 1
                } else {
                    high = middle
                }
            }
            guard low > 0, offset < starts[low - 1] + entries[low - 1].length else { return nil }
            return low - 1
        }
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

    // The shape is the resource as it was when the guest set the cursor, which a save keeps.
    private struct Cursor {
        var image: CGImage?
        var shape: Resource?
        var x: Int
        var y: Int
        var hotX = 0
        var hotY = 0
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

    // `width` and `height` are the scanout's preferred size, which the guest learns from GET_DISPLAY_INFO and the
    // EDID. `presented` gets the scanout's size, and whether the guest drew on it, when the driver sets it up or
    // flushes to it, and `changed` each new frame, the cursor's too, both with `deviceLock` held.
    init(
        memory: GuestMemory, width: Int, height: Int,
        presented: @escaping @Sendable (_ width: Int, _ height: Int, _ isDrawn: Bool) -> Void = { _, _, _ in },
        changed: @escaping @Sendable () -> Void = {},
        interruptLine: @escaping @Sendable (Bool) -> Void, sendMessage: @escaping @Sendable (UInt64, UInt32) -> Void
    ) {
        preferred = (width, height)
        self.presented = presented
        self.changed = changed
        super.init(
            memory: memory, deviceType: 16, classCode: 0x03_8000, features: Self.edidFeature, queueSizes: [256, 256],
            barSize: Self.barSize, interruptLine: interruptLine, sendMessage: sendMessage)
    }

    // MARK: - Configuration (5.7.4)

    // events_read, events_clear, num_scanouts and num_capsets: one scanout, no capability sets.
    override func readDeviceSpecific(at offset: UInt64, width: Int) -> UInt64 {
        Self.read(
            AML.bytes(events) + AML.bytes(UInt32(0)) + AML.bytes(UInt32(1)) + AML.bytes(UInt32(0)), at: offset,
            width: width)
    }

    // Writing a bit of events_clear clears that event; events_read is the device's.
    override func writeDeviceSpecific(_ value: UInt64, at offset: UInt64, width: Int) {
        guard (4..<8).contains(offset) else { return }
        let cleared = UInt32(truncatingIfNeeded: value << (8 * (offset - 4))) & events
        events &= ~cleared
        guard cleared & Self.displayEvent != 0, change?.state == .announced else { return }
        // Linux clears the event right after it rings for GET_DISPLAY_INFO, without waiting for the reply.
        if change?.isServed == false {
            drainQueues()
        }
        let isServed = change?.isServed == true
        change?.state =
            isServed ? .acknowledged : .failed("the driver cleared the display event without reading the new size")
    }

    override func driverReady() {
        if let vector = configurationMessageVector {
            Self.logger.notice("The GPU's driver is ready, with MSI-X and configuration vector \(vector)")
        } else {
            Self.logger.notice(
                "The GPU's driver is ready without MSI-X, as the firmware's is: changes wait for the next driver")
        }
    }

    // The size stays, as it describes the monitor; the event goes with the driver that did not take it.
    override func resetDeviceSpecific() {
        resources = [:]
        scanout = nil
        cursor = nil
        frames += 1
        events = 0
        served = nil
        if change?.state == .announced {
            change?.state = .pending("the driver reset the device")
        }
    }

    // A new preferred size, of the engine's display rule. The driver learns of it at once when it has MSI-X, and
    // otherwise when it starts next.
    func setPreferredSize(width: Int, height: Int) -> (number: Int, state: ChangeState) {
        deviceLock.withLock {
            changes += 1
            if preferred == (width, height), served.map({ $0 == (width, height) }) == true,
                events & Self.displayEvent == 0
            {
                change = Change(number: changes, width: width, height: height, isServed: true, state: .acknowledged)
                return (changes, .acknowledged)
            }
            preferred = (width, height)
            events |= Self.displayEvent
            announceConfigurationChange()
            let state: ChangeState =
                if !isDriverReady {
                    .pending("the display driver has not started")
                } else if configurationMessageVector == nil {
                    .pending("the display driver does not use MSI-X")
                } else {
                    .announced
                }
            change = Change(number: changes, width: width, height: height, state: state)
            return (changes, state)
        }
    }

    // Nil once a later size replaced it.
    func state(ofChange number: Int) -> ChangeState? {
        deviceLock.withLock { change?.number == number ? change?.state : nil }
    }

    // MARK: - Queues

    // On the vCPU thread that rang, with `deviceLock` held: the work runs on the device's queue.
    override func process(queue index: Int) {
        let wasScheduled = isScheduled.withLock { scheduled in
            let was = scheduled
            scheduled = true
            return was
        }
        guard !wasScheduled else { return }
        work.async { [self] in
            isScheduled.withLock { $0 = false }
            deviceLock.withLock { drainQueues() }
        }
    }

    // With `deviceLock` held.
    private func drainQueues() {
        guard isDriverReady else { return }
        for index in queues.indices where queues[index].enabled {
            drain(queue: index)
        }
    }

    // Waits for the work scheduled so far, as the machine's teardown does.
    func finishWork() {
        work.sync {}
    }

    override func stop() {
        super.stop()
        finishWork()
    }

    private func drain(queue index: Int) {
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
            reply.append(contentsOf: AML.bytes(UInt32(preferred.width)) + AML.bytes(UInt32(preferred.height)))
            reply.append(contentsOf: AML.bytes(UInt32(1)) + AML.bytes(UInt32(0)))
            reply.append(Data(count: 24 * 15))
            served = preferred
            if let pending = change, pending.state == .announced, (pending.width, pending.height) == preferred {
                change?.isServed = true
            }
            return reply
        case Command.getEDID:
            guard let scanoutID = word(24) else { return header(Response.invalidParameter, for: request) }
            guard scanoutID == 0 else { return header(Response.invalidScanout, for: request) }
            guard let edid = EDID(width: preferred.width, height: preferred.height)?.bytes else {
                return header(Response.unspecified, for: request)
            }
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
            if let scanout, scanout.resource == id {
                frames += 1
                if !scanoutDrawn, let resource = resources[id] {
                    scanoutDrawn = Self.showsColor(resource, in: Rectangle(request, at: 24))
                }
                presented(scanout.rectangle.width, scanout.rectangle.height, drawnScanout)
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
        guard Self.bitmapInfo(format, alpha: false) != nil, (1...Self.largestSide).contains(width),
            (1...Self.largestSide).contains(height)
        else { return Response.invalidParameter }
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
        if scanout?.resource != id {
            scanoutDrawn = false
        }
        scanout = (id, rectangle)
        frames += 1
        presented(rectangle.width, rectangle.height, drawnScanout)
        return Response.noData
    }

    // As QEMU does it: the backing has the resource's layout, and `offset` is where the rectangle starts in it.
    private func transfer(_ request: Data) -> UInt32 {
        let rectangle = Rectangle(request, at: 24)
        let offset = Int(clamping: request.le(UInt64.self, at: 40))
        let id = request.le(UInt32.self, at: 48)
        // Out of the table while it changes, so its pixels are not copied first.
        guard var resource = resources.removeValue(forKey: id) else { return Response.invalidResource }
        defer { resources[id] = resource }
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
        return copied ? Response.noData : Response.invalidParameter
    }

    // Copies `count` bytes from the backing's byte `offset` on.
    private func gather(
        _ backing: Backing, at offset: Int, count: Int, into destination: UnsafeMutableRawPointer
    ) -> Bool {
        guard var index = backing.entry(holding: offset) else { return false }
        var copied = 0
        while copied < count, index < backing.entries.count {
            let entry = backing.entries[index]
            let start = offset + copied - backing.starts[index]
            let length = min(entry.length - start, count - copied)
            guard let source = memory.host(entry.address + UInt64(start), count: length) else { return false }
            (destination + copied).copyMemory(from: source, byteCount: length)
            copied += length
            index += 1
        }
        return copied == count
    }

    private func attach(id: UInt32, entries count: Int, in request: Data) -> UInt32 {
        guard resources[id] != nil else { return Response.invalidResource }
        guard resources[id]?.backing == nil else { return Response.unspecified }
        guard count > 0, request.count >= 32 + count * 16 else { return Response.invalidParameter }
        var backing = Backing()
        for index in 0..<count {
            let address = request.le(UInt64.self, at: 32 + index * 16)
            let length = Int(request.le(UInt32.self, at: 40 + index * 16))
            guard memory.host(address, count: length) != nil else { return Response.invalidParameter }
            backing.append(address: address, length: length)
        }
        resources[id]?.backing = backing
        return Response.noData
    }

    // The cursor is a 64 by 64 resource the guest filled before (5.7.6.6); resource 0 hides it. Only UPDATE_CURSOR
    // carries the hot spot, at 44 and 48, as Linux sends it.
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
        let shape = resources[id].map {
            Resource(format: $0.format, width: $0.width, height: $0.height, pixels: $0.pixels)
        }
        cursor = shape.flatMap(Self.cursorImage).map {
            Cursor(
                image: $0, shape: shape, x: x, y: y, hotX: Int(request.le(UInt32.self, at: 44)),
                hotY: Int(request.le(UInt32.self, at: 48)))
        }
        frames += 1
    }

    // Where the guest's cursor points on the scanout, its position plus the hot spot, kept on the scanout; nil while
    // the guest hides it, as games do, or has no scanout. Capture Pointer's end shows the Mac's pointer there
    // (ADR-0113).
    var pointer: (x: Int, y: Int)? {
        deviceLock.withLock {
            guard let scanout, let cursor, cursor.image != nil else { return nil }
            let (width, height) = (scanout.rectangle.width, scanout.rectangle.height)
            return (min(max(cursor.x + cursor.hotX, 0), width - 1), min(max(cursor.y + cursor.hotY, 0), height - 1))
        }
    }

    private static func cursorImage(_ shape: Resource) -> CGImage? {
        image(of: shape, in: Rectangle(x: 0, y: 0, width: shape.width, height: shape.height), alpha: true)
    }

    // MARK: - Saved state (ADR-0064)

    struct SavedResource: Codable, Equatable, Sendable {
        var id: UInt32
        var format: UInt32
        var width: Int
        var height: Int
        var pixels: Data
        // In order; nil without a backing.
        var backing: [SavedBacking]?
    }

    struct SavedBacking: Codable, Equatable, Sendable {
        var address: UInt64
        var length: Int
    }

    struct SavedSize: Codable, Equatable, Sendable {
        var width: Int
        var height: Int
    }

    struct SavedRectangle: Codable, Equatable, Sendable {
        var x: Int
        var y: Int
        var width: Int
        var height: Int
    }

    struct SavedCursor: Codable, Equatable, Sendable {
        var shape: SavedResource?
        var x: Int
        var y: Int
        var hotX: Int
        var hotY: Int
    }

    // The resources with their pixels and backing, the scanout, the cursor, and the size the host prefers with the
    // event that announces it (ADR-0044). A size the host asked for and waits on does not outlive the run.
    struct SavedState: Codable, Equatable, Sendable {
        var transport: TransportState
        var preferredWidth: Int
        var preferredHeight: Int
        var served: SavedSize?
        var events: UInt32
        var resources: [SavedResource]
        var scanout: UInt32?
        var scanoutRectangle: SavedRectangle?
        var scanoutDrawn: Bool
        var cursor: SavedCursor?
        var frames: Int
    }

    // The commands under way finish, and the host's new sizes notify nothing until `resume`.
    func quiesce() {
        quiesceTransport()
        finishWork()
    }

    func resume() {
        resumeTransport()
        process(queue: 0)
    }

    func capture() -> DeviceState {
        deviceLock.withLock {
            func saved(_ id: UInt32, _ resource: Resource) -> SavedResource {
                SavedResource(
                    id: id, format: resource.format, width: resource.width, height: resource.height,
                    pixels: resource.pixels,
                    backing: resource.backing?.entries.map { SavedBacking(address: $0.address, length: $0.length) })
            }
            return .gpu(
                SavedState(
                    transport: capturedTransport(), preferredWidth: preferred.width, preferredHeight: preferred.height,
                    served: served.map { SavedSize(width: $0.width, height: $0.height) }, events: events,
                    resources: resources.sorted { $0.key < $1.key }.map { saved($0.key, $0.value) },
                    scanout: scanout?.resource,
                    scanoutRectangle: scanout.map {
                        SavedRectangle(
                            x: $0.rectangle.x, y: $0.rectangle.y, width: $0.rectangle.width,
                            height: $0.rectangle.height)
                    },
                    scanoutDrawn: scanoutDrawn,
                    cursor: cursor.map {
                        SavedCursor(
                            shape: $0.shape.map { saved(0, $0) }, x: $0.x, y: $0.y, hotX: $0.hotX, hotY: $0.hotY)
                    },
                    frames: frames))
        }
    }

    // Within the limits the commands keep: formats of 5.7.6.8, 256 MiB of pixels in all, backing in memory, and a
    // scanout inside its resource.
    func restore(_ saved: DeviceState) throws {
        guard case .gpu(let saved) = saved else { throw DeviceState.mismatch("the virtio GPU", saved) }
        let name = "the virtio GPU"
        func resource(_ saved: SavedResource) throws -> Resource {
            guard Self.bitmapInfo(saved.format, alpha: false) != nil, (1...Self.largestSide).contains(saved.width),
                (1...Self.largestSide).contains(saved.height), saved.pixels.count == saved.width * saved.height * 4
            else { throw DeviceState.invalid(name, "has a resource of another format or size") }
            var resource = Resource(
                format: saved.format, width: saved.width, height: saved.height, pixels: saved.pixels)
            if let entries = saved.backing {
                var backing = Backing()
                for entry in entries {
                    guard (0...Int(UInt32.max)).contains(entry.length),
                        memory.host(entry.address, count: entry.length) != nil
                    else { throw DeviceState.invalid(name, "has a resource backed outside memory") }
                    backing.append(address: entry.address, length: entry.length)
                }
                resource.backing = backing
            }
            return resource
        }
        guard saved.preferredWidth > 0, saved.preferredHeight > 0,
            EDID(width: saved.preferredWidth, height: saved.preferredHeight) != nil,
            saved.events & ~Self.displayEvent == 0, saved.frames >= 0,
            saved.resources.allSatisfy({ $0.id != 0 }), Set(saved.resources.map(\.id)).count == saved.resources.count
        else { throw DeviceState.invalid(name, "has a display or resources this device cannot have") }
        var restored: [UInt32: Resource] = [:]
        for entry in saved.resources {
            restored[entry.id] = try resource(entry)
        }
        guard restored.values.reduce(0, { $0 + $1.pixels.count }) <= Self.resourceLimit else {
            throw DeviceState.invalid(name, "has more than \(Self.resourceLimit >> 20) MiB of resources")
        }
        var shownScanout: (resource: UInt32, rectangle: Rectangle)?
        if let id = saved.scanout, let rectangle = saved.scanoutRectangle {
            let area = Rectangle(x: rectangle.x, y: rectangle.y, width: rectangle.width, height: rectangle.height)
            guard let shown = restored[id], area.fits(shown) else {
                throw DeviceState.invalid(name, "shows a scanout outside its resource")
            }
            shownScanout = (id, area)
        }
        let restoredCursor = try saved.cursor.map { cursor in
            let position = Int(Int32.min)...Int(Int32.max)
            let hotSpot = 0...Int(UInt32.max)
            guard position.contains(cursor.x), position.contains(cursor.y), hotSpot.contains(cursor.hotX),
                hotSpot.contains(cursor.hotY)
            else { throw DeviceState.invalid(name, "has a cursor this device cannot have") }
            let shape = try cursor.shape.map(resource)
            return Cursor(
                image: shape.flatMap(Self.cursorImage), shape: shape, x: cursor.x, y: cursor.y, hotX: cursor.hotX,
                hotY: cursor.hotY)
        }
        try deviceLock.withLock {
            try restoreTransport(saved.transport, device: name)
            preferred = (saved.preferredWidth, saved.preferredHeight)
            served = saved.served.map { ($0.width, $0.height) }
            events = saved.events
            change = nil
            resources = restored
            scanout = shownScanout
            scanoutDrawn = saved.scanoutDrawn
            cursor = restoredCursor
            frames = saved.frames
        }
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

    // Windows shows black while it changes the mode: in the flush with which viogpudo sets the new scanout up, and in
    // its first present after that (ADR-0044).
    private var drawnScanout: Bool {
        scanout != nil && scanoutDrawn
    }

    var isDrawn: Bool { deviceLock.withLock { drawnScanout } }

    var drawnSize: (width: Int, height: Int)? {
        deviceLock.withLock { drawnScanout ? scanout.map { ($0.rectangle.width, $0.rectangle.height) } : nil }
    }

    // Whether any pixel of every eighth row and column of the rectangle has a colour; the padding or alpha byte does
    // not count.
    private static func showsColor(_ resource: Resource, in rectangle: Rectangle) -> Bool {
        guard rectangle.fits(resource) else { return false }
        let color: UInt32 =
            switch resource.format {
            case 3, 4, 68, 121: 0xFFFF_FF00
            default: 0x00FF_FFFF
            }
        let rowBytes = resource.width * 4
        return resource.pixels.withUnsafeBytes { pixels in
            for row in stride(from: rectangle.y, to: rectangle.y + rectangle.height, by: 8) {
                for column in stride(from: rectangle.x, to: rectangle.x + rectangle.width, by: 8)
                where pixels.loadUnaligned(fromByteOffset: row * rowBytes + column * 4, as: UInt32.self) & color != 0 {
                    return true
                }
            }
            return false
        }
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
