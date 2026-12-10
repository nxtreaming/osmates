import CoreGraphics
import Foundation
import OSMatesDomain
import OSMatesGPU
import Synchronization
import os

// A virtio GPU in 2D mode (VIRTIO 1.3, 5.7, whose section numbers these are) with one or more scanouts and EDID,
// without legacy VGA, beside the ramfb the firmware draws on (ADR-0030). Its requests decode as the virgl GPU's
// do (`GPURequest`). Its resources live in the host, and the guest's backing pages reach them by TRANSFER_TO_HOST_2D. A
// doorbell only schedules the queues' work, which runs in order on a queue of the device's own with `deviceLock`
// held. The host changes a scanout's preferred size while the machine runs, with a display event (ADR-0044). Each
// scanout is a display of its own, with its own size, resource, cursor and frames; resources are the device's
// (ADR-0188). Where the guest draws every scanout they are ports, which a monitor connects to and leaves while the
// machine runs (ADR-0226).
final class VirtioGPU: VirtioPCIFunction, StatefulDevice, @unchecked Sendable {
    // `scanouts`, `events`, `changes` and `resources` are guarded by `deviceLock`; `isScheduled` guards itself.
    static let edidFeature: UInt64 = 1 << 1
    // Host memory all resources may take together: 64 MiB a port and 64 MiB more, so that the largest display's mode
    // change, which makes the new framebuffer before it frees the old, fits beside the others (ADR-0226); 256 MiB for a
    // GPU without ports.
    static let resourceLimit = 256 << 20
    static let portBudget = 64 << 20
    // A resource's width or height at most, checked before their product.
    static let largestSide = 1 << 14
    // A request's readable part: an ATTACH_BACKING of a 8K framebuffer in 4 KiB pages fits.
    private static let requestLimit = 1 << 20
    // viogpudo gives its framebuffers as much memory as BAR 0 has, at each start: one of 4088 x 4095 or 5120 x 3200
    // fits (ADR-0206).
    static let barSize: UInt64 = 64 << 20
    // VIRTIO_GPU_EVENT_DISPLAY.
    static let displayEvent: UInt32 = 1
    static let scanoutCounts = DisplaySpec.counts

    // virtio_gpu removes the ramfb's framebuffer only for VGA; viogpudo would take a VGA function's BAR 0 (ADR-0057).
    static func classCode(for system: GuestOperatingSystem?) -> UInt32 {
        system == .linux ? 0x03_0000 : 0x03_8000
    }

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

    // A display of the device: the size and scale the host prefers for it, which GET_DISPLAY_INFO and its EDID give,
    // whether a monitor is connected and where the host suggests the guest place it, the part of a resource the driver
    // shows on it, and its cursor.
    private struct Scanout {
        var preferred: DisplaySpec
        var isConnected = true
        var place: (x: Int, y: Int)?
        // What GET_DISPLAY_INFO last answered since the driver started.
        var served: (width: Int, height: Int)?
        var change: Change?
        var shown: (resource: UInt32, rectangle: Rectangle)?
        // Whether a flush to it showed anything but black since the driver set it up on its resource.
        var isDrawn = false
        // Counts its flushes and its cursor's moves, so that a view knows when there is something new to show, and
        // the flushes alone, for frames without the cursor.
        var frames = 0
        var pictures = 0
        var cursor: Cursor?
    }

    let scanoutCount: Int
    // Each scanout's EDID has a serial number, its index plus 1, which the guest agent matches outputs by (ADR-0226).
    let hasPorts: Bool
    let resourceLimit: Int
    // Whose display rule and physical size the EDID follows, and whether it says HDR (ADR-0206).
    let system: GuestOperatingSystem?
    let highDynamicRange: Bool
    private var scanouts: [Scanout]
    private var events: UInt32 = 0
    private var changes = 0
    private let presented: @Sendable (_ scanout: Int, _ width: Int, _ height: Int, _ isDrawn: Bool) -> Void
    private let changed: @Sendable (_ scanout: Int) -> Void
    private let cursorChanged: @Sendable (_ scanout: Int, _ shape: CursorShape?) -> Void
    private let work = DispatchQueue(label: "com.osmates.hypervisor.virtio-gpu")
    private let isScheduled = Mutex(false)
    private var resources: [UInt32: Resource] = [:]

    private struct Resource {
        var format: UInt32
        var width: Int
        var height: Int
        var pixels: Data
        var backing: Backing?
        // For the log: whether a scanout showed it, and whether its next whole-frame transfer is logged.
        var wasShown = false
        var logsWholeFrame = false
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

    private struct Rectangle: Equatable {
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

        init(_ rectangle: GPURectangle) {
            x = Int(rectangle.x)
            y = Int(rectangle.y)
            width = Int(rectangle.width)
            height = Int(rectangle.height)
        }

        func fits(_ resource: Resource) -> Bool {
            x >= 0 && y >= 0 && width > 0 && height > 0 && x + width <= resource.width && y + height <= resource.height
        }

        // Nil when they do not meet.
        func intersection(_ other: Rectangle) -> Rectangle? {
            let left = max(x, other.x)
            let top = max(y, other.y)
            let right = min(x + width, other.x + other.width)
            let bottom = min(y + height, other.y + other.height)
            guard right > left, bottom > top else { return nil }
            return Rectangle(x: left, y: top, width: right - left, height: bottom - top)
        }
    }

    // A scanout's cursor image and hot spot, for the Mac's pointer to wear (ADR-0226).
    struct CursorShape: @unchecked Sendable {
        // A CGImage is immutable.
        let image: CGImage
        let hotX: Int
        let hotY: Int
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

    private typealias Response = GPUResponse

    // `width`, `height` and `scale` are each scanout's preferred size, which the guest learns from GET_DISPLAY_INFO and
    // the EDID; with `ports`, the first `connected` of them have a monitor. `presented` gets a scanout's size, and
    // whether the guest drew on it, when the driver sets it up or flushes to it, `changed` each new frame of a
    // scanout, its cursor's too, and `cursorChanged` a scanout's new cursor shape or none, all with `deviceLock` held.
    init(
        memory: GuestMemory, width: Int, height: Int, scale: Int = 1, system: GuestOperatingSystem? = nil,
        highDynamicRange: Bool = false, scanouts: Int = 1, ports: Bool = false, connected: Int? = nil,
        presented: @escaping @Sendable (_ scanout: Int, _ width: Int, _ height: Int, _ isDrawn: Bool) -> Void = {
            _, _, _, _ in
        },
        changed: @escaping @Sendable (_ scanout: Int) -> Void = { _ in },
        cursorChanged: @escaping @Sendable (_ scanout: Int, _ shape: CursorShape?) -> Void = { _, _ in },
        powerManaged: Bool = false,
        interruptLine: @escaping @Sendable (Bool) -> Void, sendMessage: @escaping @Sendable (UInt64, UInt32) -> Void
    ) {
        precondition(Self.scanoutCounts.contains(scanouts), "a GPU of \(scanouts) scanouts")
        scanoutCount = scanouts
        hasPorts = ports
        resourceLimit = ports ? Self.portBudget * (scanouts + 1) : Self.resourceLimit
        self.system = system
        self.highDynamicRange = highDynamicRange
        let preferred = DisplaySpec(width: width, height: height, scale: scale)
        let connected = connected ?? scanouts
        self.scanouts = (0..<scanouts).map { Scanout(preferred: preferred, isConnected: $0 < max(connected, 1)) }
        self.presented = presented
        self.changed = changed
        self.cursorChanged = cursorChanged
        super.init(
            memory: memory, deviceType: 16, classCode: Self.classCode(for: system), features: Self.edidFeature,
            queueSizes: [256, 256], barSize: Self.barSize, powerManaged: powerManaged, interruptLine: interruptLine,
            sendMessage: sendMessage)
    }

    // MARK: - Configuration (5.7.4)

    // events_read, events_clear, num_scanouts and num_capsets: no capability sets.
    override func readDeviceSpecific(at offset: UInt64, width: Int) -> UInt64 {
        Self.read(
            AML.bytes(events) + AML.bytes(UInt32(0)) + AML.bytes(UInt32(scanoutCount)) + AML.bytes(UInt32(0)),
            at: offset, width: width)
    }

    // Writing a bit of events_clear clears that event; events_read is the device's. One display event announces the
    // changes of every scanout.
    override func writeDeviceSpecific(_ value: UInt64, at offset: UInt64, width: Int) {
        guard (4..<8).contains(offset) else { return }
        let cleared = UInt32(truncatingIfNeeded: value << (8 * (offset - 4))) & events
        events &= ~cleared
        let announced = scanouts.indices.filter { scanouts[$0].change?.state == .announced }
        guard cleared & Self.displayEvent != 0, !announced.isEmpty else { return }
        // Linux clears the event right after it rings for GET_DISPLAY_INFO, without waiting for the reply.
        if announced.contains(where: { scanouts[$0].change?.isServed == false }) {
            drainQueues()
        }
        for index in announced {
            let isServed = scanouts[index].change?.isServed == true
            scanouts[index].change?.state =
                isServed ? .acknowledged : .failed("the driver cleared the display event without reading the new size")
        }
    }

    override func driverReady() {
        if let vector = configurationMessageVector {
            Self.logger.notice("The GPU's driver is ready, with MSI-X and configuration vector \(vector)")
        } else {
            Self.logger.notice(
                "The GPU's driver is ready without MSI-X, as the firmware's is: changes wait for the next driver")
        }
    }

    // The sizes and connections stay, as they describe the monitors; the event goes with the driver that did not take
    // it.
    override func resetDeviceSpecific() {
        resources = [:]
        events = 0
        for index in scanouts.indices {
            scanouts[index].shown = nil
            if scanouts[index].cursor != nil {
                cursorChanged(index, nil)
            }
            scanouts[index].cursor = nil
            scanouts[index].served = nil
            if scanouts[index].change?.state == .announced {
                scanouts[index].change?.state = .pending("the driver reset the device")
            }
            newFrame(on: index)
        }
    }

    // With `deviceLock` held.
    private func newFrame(on index: Int, picture: Bool = true) {
        scanouts[index].frames += 1
        if picture {
            scanouts[index].pictures += 1
        }
        changed(index)
    }

    // The monitor of a scanout's preferred size: a Windows display's physical size, HDR where the machine has it, and a
    // port's serial number.
    func edid(of display: DisplaySpec, scanout index: Int) -> EDID? {
        let size = display.windowsPhysicalSize
        return EDID(
            width: display.width, height: display.height,
            limits: DisplaySpec.limits(engine: .hypervisor, system: system, scale: display.scale),
            imageSize: system == .windows ? EDID.ImageSize(width: size.width, height: size.height) : nil,
            offersHighRefresh: true, highDynamicRange: highDynamicRange ? .standard : nil,
            serial: hasPorts ? UInt32(index + 1) : nil)
    }

    // Which ports have a monitor, and where the host suggests the guest place each, which no guest reads yet: one
    // display event announces the whole change, and none goes while one the driver has not cleared is set. Port 0 stays
    // connected. With `deviceLock` taken here.
    func setConnections(_ connected: Set<Int>, places: [Int: (x: Int, y: Int)] = [:]) {
        deviceLock.withLock {
            var changed = false
            for index in scanouts.indices {
                let isConnected = index == 0 || connected.contains(index)
                let place = places[index]
                if scanouts[index].isConnected != isConnected || scanouts[index].place?.x != place?.x
                    || scanouts[index].place?.y != place?.y
                {
                    scanouts[index].isConnected = isConnected
                    scanouts[index].place = place
                    changed = true
                }
            }
            guard changed else { return }
            let isAnnounced = events & Self.displayEvent != 0
            events |= Self.displayEvent
            if !isAnnounced {
                announceConfigurationChange()
            }
        }
    }

    var connections: Set<Int> {
        deviceLock.withLock { Set(scanouts.indices.filter { scanouts[$0].isConnected }) }
    }

    // A new preferred size of a scanout, of the engine's display rule. The driver learns of it at once when it has
    // MSI-X, and otherwise when it starts next.
    func setPreferredSize(width: Int, height: Int, scale: Int = 1, scanout index: Int = 0)
        -> (number: Int, state: ChangeState)
    {
        deviceLock.withLock {
            changes += 1
            guard scanouts.indices.contains(index) else { return (changes, .failed("the GPU has no scanout \(index)")) }
            let scanout = scanouts[index]
            let display = DisplaySpec(width: width, height: height, scale: scale)
            if scanout.preferred.sameSize(as: display), scanout.served.map({ $0 == (width, height) }) == true,
                events & Self.displayEvent == 0
            {
                scanouts[index].change = Change(
                    number: changes, width: width, height: height, isServed: true, state: .acknowledged)
                return (changes, .acknowledged)
            }
            scanouts[index].preferred = display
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
            scanouts[index].change = Change(number: changes, width: width, height: height, state: state)
            return (changes, state)
        }
    }

    // Nil once a later size of its scanout replaced it.
    func state(ofChange number: Int) -> ChangeState? {
        deviceLock.withLock { scanouts.lazy.compactMap(\.change).first { $0.number == number }?.state }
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
            complete(chain, written: Virtqueue.write(handle(request), into: chain, of: memory), on: index)
        }
    }

    // The reply copies a fenced request's fence (5.7.6.7): the device finishes each command before it returns it.
    private func handle(_ bytes: Data) -> Data {
        let request: GPURequest
        do {
            request = try GPURequest(bytes)
        } catch {
            let type = (error as? GPURequestError)?.response ?? Response.unspecified
            return GPUReply.header(type, for: GPURequest.Header(bytes))
        }
        func reply(_ type: UInt32) -> Data { GPUReply.header(type, for: request.header) }
        switch request.command {
        case .getDisplayInfo:
            return displayInfo(for: request.header)
        case .getEDID(let scanoutID):
            guard let index = scanoutIndex(scanoutID) else { return reply(Response.invalidScanout) }
            guard let edid = edid(of: scanouts[index].preferred, scanout: index) else {
                return reply(Response.unspecified)
            }
            return GPUReply.edid(for: request.header, edid.bytes)
        case .resourceCreate2D(let id, let format, let width, let height):
            return reply(create(id: id, format: format, width: Int(width), height: Int(height)))
        case .resourceUnref(let id):
            guard resources.removeValue(forKey: id) != nil else { return reply(Response.invalidResource) }
            Self.logger.notice("GPU resource \(id) unreferenced")
            for index in scanouts.indices where scanouts[index].shown?.resource == id {
                Self.logger.notice("GPU scanout \(index) turned off with resource \(id)")
                scanouts[index].shown = nil
            }
            return reply(Response.noData)
        case .setScanout(let rectangle, let scanoutID, let id):
            return reply(setScanout(Rectangle(rectangle), scanout: scanoutID, resource: id))
        case .resourceFlush(let rectangle, let id):
            guard resources[id] != nil else { return reply(Response.invalidResource) }
            flush(Rectangle(rectangle), resource: id)
            return reply(Response.noData)
        case .transferToHost2D(let rectangle, let offset, let id):
            return reply(transfer(Rectangle(rectangle), offset: Int(clamping: offset), resource: id))
        case .attachBacking(let id, let entries):
            return reply(attach(id: id, entries: entries))
        case .detachBacking(let id):
            guard resources[id] != nil else { return reply(Response.invalidResource) }
            resources[id]?.backing = nil
            return reply(Response.noData)
        case .updateCursor(let cursor):
            updateCursor(cursor, shape: true)
            return reply(Response.noData)
        case .moveCursor(let cursor):
            updateCursor(cursor, shape: false)
            return reply(Response.noData)
        default:
            return reply(Response.unspecified)
        }
    }

    // MARK: - Commands

    // Every connected scanout enabled at its preferred size, at the place the host suggests, else side by side from
    // scanout 0 at the origin, as a desktop of monitors in a row starts.
    private func displayInfo(for header: GPURequest.Header) -> Data {
        var x = 0
        let modes = scanouts.map { scanout in
            let (width, height) = (scanout.preferred.width, scanout.preferred.height)
            guard scanout.isConnected else {
                return GPUScanoutMode(x: 0, y: 0, width: width, height: height, enabled: false)
            }
            defer { x += width }
            let place = scanout.place ?? (x, 0)
            return GPUScanoutMode(x: place.x, y: place.y, width: width, height: height)
        }
        for index in scanouts.indices {
            let preferred = (scanouts[index].preferred.width, scanouts[index].preferred.height)
            scanouts[index].served = preferred
            if let pending = scanouts[index].change, pending.state == .announced,
                (pending.width, pending.height) == preferred
            {
                scanouts[index].change?.isServed = true
            }
        }
        return GPUReply.displayInfo(for: header, scanouts: modes)
    }

    private func scanoutIndex(_ id: UInt32) -> Int? {
        id < scanoutCount ? Int(id) : nil
    }

    // To every scanout that shows the resource and the rectangle meets, as QEMU's does (5.7.6.8).
    private func flush(_ rectangle: Rectangle, resource id: UInt32) {
        for index in scanouts.indices {
            guard let shown = scanouts[index].shown, shown.resource == id,
                let area = rectangle.intersection(shown.rectangle)
            else { continue }
            newFrame(on: index)
            if !scanouts[index].isDrawn, let resource = resources[id] {
                scanouts[index].isDrawn = Self.showsColor(resource, in: area)
            }
            presented(index, shown.rectangle.width, shown.rectangle.height, isDrawn(index))
        }
    }

    private func create(id: UInt32, format: UInt32, width: Int, height: Int) -> UInt32 {
        guard id != 0, resources[id] == nil else { return Response.invalidResource }
        guard Self.bitmapInfo(format, alpha: false) != nil, (1...Self.largestSide).contains(width),
            (1...Self.largestSide).contains(height)
        else { return Response.invalidParameter }
        let size = width * height * 4
        let used = resources.values.reduce(0) { $0 + $1.pixels.count }
        guard size <= resourceLimit - used else { return Response.outOfMemory }
        resources[id] = Resource(format: format, width: width, height: height, pixels: Data(count: size))
        Self.logger.notice("GPU resource \(id) created, \(width) x \(height) in format \(format)")
        return Response.noData
    }

    // Resource 0 turns the scanout off.
    private func setScanout(_ rectangle: Rectangle, scanout scanoutID: UInt32, resource id: UInt32) -> UInt32 {
        guard let index = scanoutIndex(scanoutID) else { return Response.invalidScanout }
        guard id != 0 else {
            if let shown = scanouts[index].shown {
                Self.logger.notice("GPU scanout \(index) turned off, from resource \(shown.resource)")
            }
            scanouts[index].shown = nil
            newFrame(on: index)
            return Response.noData
        }
        guard let resource = resources[id] else { return Response.invalidResource }
        guard rectangle.fits(resource) else { return Response.invalidParameter }
        // Linux flips between its resources every frame: a flip at the same rectangle goes unlogged.
        if !resource.wasShown || scanouts[index].shown?.rectangle != rectangle {
            Self.logger.notice(
                """
                GPU scanout \(index) shows resource \(id) at \(rectangle.x), \(rectangle.y), \
                \(rectangle.width) x \(rectangle.height)
                """)
            resources[id]?.wasShown = true
            resources[id]?.logsWholeFrame = true
        }
        if scanouts[index].shown?.resource != id {
            scanouts[index].isDrawn = false
        }
        scanouts[index].shown = (id, rectangle)
        newFrame(on: index)
        presented(index, rectangle.width, rectangle.height, isDrawn(index))
        return Response.noData
    }

    // As QEMU does it: the backing has the resource's layout, and `offset` is where the rectangle starts in it.
    private func transfer(_ rectangle: Rectangle, offset: Int, resource id: UInt32) -> UInt32 {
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
        if copied, resource.logsWholeFrame,
            rectangle == Rectangle(x: 0, y: 0, width: resource.width, height: resource.height)
        {
            resource.logsWholeFrame = false
            let content = Self.showsColor(resource, in: rectangle) ? "with colour" : "all black"
            Self.logger.notice("GPU resource \(id) took its whole frame from its backing, \(content, privacy: .public)")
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

    private func attach(id: UInt32, entries: [GPUMemoryEntry]) -> UInt32 {
        guard resources[id] != nil else { return Response.invalidResource }
        guard resources[id]?.backing == nil else { return Response.unspecified }
        var backing = Backing()
        for entry in entries {
            let length = Int(entry.length)
            guard memory.host(entry.address, count: length) != nil else { return Response.invalidParameter }
            backing.append(address: entry.address, length: length)
        }
        resources[id]?.backing = backing
        let bytes = backing.entries.reduce(0) { $0 + $1.length }
        Self.logger.notice("GPU resource \(id) backed by \(backing.entries.count) pieces, \(bytes) bytes")
        return Response.noData
    }

    // The cursor is a 64 by 64 resource the guest filled before (5.7.6.6); resource 0 hides it. Only UPDATE_CURSOR
    // carries the hot spot, at 44 and 48, as Linux sends it. Each scanout has its own, as QEMU keeps one a scanout and
    // Linux's virtio_gpu a cursor plane an output: a command changes the cursor of the scanout it names alone, so a
    // guest that turns one output's cursor off after it set another's keeps that one shown (ADR-0226). A scanout the
    // device lacks changes nothing.
    private func updateCursor(_ update: GPUCursor, shape: Bool) {
        guard let index = scanoutIndex(update.scanout) else { return }
        let x = Int(update.x)
        let y = Int(update.y)
        defer { newFrame(on: index, picture: false) }
        guard shape else {
            scanouts[index].cursor?.x = x
            scanouts[index].cursor?.y = y
            return
        }
        let shape = resources[update.resource].map {
            Resource(format: $0.format, width: $0.width, height: $0.height, pixels: $0.pixels)
        }
        scanouts[index].cursor = shape.flatMap(Self.cursorImage).map {
            Cursor(image: $0, shape: shape, x: x, y: y, hotX: Int(update.hotX), hotY: Int(update.hotY))
        }
        cursorChanged(index, scanouts[index].cursor.flatMap(Self.shape(of:)))
    }

    private static func shape(of cursor: Cursor) -> CursorShape? {
        cursor.image.map { CursorShape(image: $0, hotX: cursor.hotX, hotY: cursor.hotY) }
    }

    // Where the guest's cursor points on scanout 0, its position plus the hot spot, kept on the scanout; nil while
    // the guest hides it there, as games do, or has no scanout. Capture Pointer's end shows the Mac's pointer there
    // (ADR-0113).
    var pointer: (x: Int, y: Int)? {
        pointer(onScanout: 0)
    }

    func pointer(onScanout index: Int) -> (x: Int, y: Int)? {
        deviceLock.withLock {
            guard scanouts.indices.contains(index), let shown = scanouts[index].shown,
                let cursor = scanouts[index].cursor, cursor.image != nil
            else { return nil }
            let (width, height) = (shown.rectangle.width, shown.rectangle.height)
            return (min(max(cursor.x + cursor.hotX, 0), width - 1), min(max(cursor.y + cursor.hotY, 0), height - 1))
        }
    }

    // The resource and rectangle each set-up scanout shows, which the machine guesses the desktop from before the
    // guest agent reports it (ADR-0226).
    var placements: [ScanoutPlacement] {
        deviceLock.withLock {
            scanouts.indices.compactMap { index in
                scanouts[index].shown.map {
                    ScanoutPlacement(
                        display: index, resource: $0.resource, x: $0.rectangle.x, y: $0.rectangle.y,
                        width: $0.rectangle.width, height: $0.rectangle.height)
                }
            }
        }
    }

    // A cursor's padding byte is its alpha: Linux's virtio_gpu makes every dumb buffer B8G8R8X8, a cursor's too, and
    // fills a cursor with ARGB, as QEMU reads it (ADR-0226).
    private static func cursorImage(_ shape: Resource) -> CGImage? {
        var shape = shape
        shape.format = alphaFormats[shape.format] ?? shape.format
        return image(of: shape, in: Rectangle(x: 0, y: 0, width: shape.width, height: shape.height), alpha: true)
    }

    // Each format with a padding byte, and the one with alpha in its place.
    private static let alphaFormats: [UInt32: UInt32] = [2: 1, 4: 3, 68: 121, 134: 67]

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

    struct SavedPlace: Codable, Equatable, Sendable {
        var x: Int
        var y: Int
    }

    // A scanout's preferred size and what GET_DISPLAY_INFO last answered (ADR-0044), its connection and suggested
    // place (ADR-0226), the resource it shows, its cursor and its frames.
    struct SavedScanout: Codable, Equatable, Sendable {
        var preferredWidth: Int
        var preferredHeight: Int
        var preferredScale: Int
        var isConnected: Bool
        var place: SavedPlace?
        var served: SavedSize?
        var resource: UInt32?
        var rectangle: SavedRectangle?
        var isDrawn: Bool
        var frames: Int
        var cursor: SavedCursor?
    }

    // The resources with their pixels and backing, each scanout, and the event that announces the sizes the host
    // prefers. A size the host asked for and waits on does not outlive the run.
    struct SavedState: Codable, Equatable, Sendable {
        var transport: TransportState
        var events: UInt32
        var resources: [SavedResource]
        var scanouts: [SavedScanout]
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
                    transport: capturedTransport(), events: events,
                    resources: resources.sorted { $0.key < $1.key }.map { saved($0.key, $0.value) },
                    scanouts: scanouts.map { scanout in
                        SavedScanout(
                            preferredWidth: scanout.preferred.width, preferredHeight: scanout.preferred.height,
                            preferredScale: scanout.preferred.scale, isConnected: scanout.isConnected,
                            place: scanout.place.map { SavedPlace(x: $0.x, y: $0.y) },
                            served: scanout.served.map { SavedSize(width: $0.width, height: $0.height) },
                            resource: scanout.shown?.resource,
                            rectangle: scanout.shown.map {
                                SavedRectangle(
                                    x: $0.rectangle.x, y: $0.rectangle.y, width: $0.rectangle.width,
                                    height: $0.rectangle.height)
                            },
                            isDrawn: scanout.isDrawn, frames: scanout.frames,
                            cursor: scanout.cursor.map {
                                SavedCursor(
                                    shape: $0.shape.map { saved(0, $0) }, x: $0.x, y: $0.y, hotX: $0.hotX,
                                    hotY: $0.hotY)
                            })
                    }))
        }
    }

    // Within the limits the commands keep: formats of 5.7.6.8, the device's budget of pixels in all, backing in
    // memory, as many scanouts as the device has, each inside its resource, and port 0 connected.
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
        guard saved.scanouts.count == scanoutCount else {
            throw DeviceState.invalid(name, "has \(saved.scanouts.count) scanouts, and the machine \(scanoutCount)")
        }
        guard
            saved.scanouts.allSatisfy({ scanout in
                scanout.frames >= 0 && DisplaySpec.scales.contains(scanout.preferredScale)
                    && edid(
                        of: DisplaySpec(
                            width: scanout.preferredWidth, height: scanout.preferredHeight,
                            scale: scanout.preferredScale), scanout: 0) != nil
                    && (scanout.isConnected || hasPorts)
            }),
            saved.scanouts.first?.isConnected == true,
            saved.events & ~Self.displayEvent == 0, saved.resources.allSatisfy({ $0.id != 0 }),
            Set(saved.resources.map(\.id)).count == saved.resources.count
        else { throw DeviceState.invalid(name, "has a display or resources this device cannot have") }
        var restored: [UInt32: Resource] = [:]
        for entry in saved.resources {
            restored[entry.id] = try resource(entry)
        }
        guard restored.values.reduce(0, { $0 + $1.pixels.count }) <= resourceLimit else {
            throw DeviceState.invalid(name, "has more than \(resourceLimit >> 20) MiB of resources")
        }
        func cursor(_ cursor: SavedCursor) throws -> Cursor {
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
        let restoredScanouts = try saved.scanouts.map { saved in
            var scanout = Scanout(
                preferred: DisplaySpec(
                    width: saved.preferredWidth, height: saved.preferredHeight, scale: saved.preferredScale),
                isConnected: saved.isConnected, place: saved.place.map { ($0.x, $0.y) },
                served: saved.served.map { ($0.width, $0.height) }, isDrawn: saved.isDrawn, frames: saved.frames,
                cursor: try saved.cursor.map(cursor))
            if let id = saved.resource, let rectangle = saved.rectangle {
                let area = Rectangle(x: rectangle.x, y: rectangle.y, width: rectangle.width, height: rectangle.height)
                guard let shown = restored[id], area.fits(shown) else {
                    throw DeviceState.invalid(name, "shows a scanout outside its resource")
                }
                scanout.shown = (id, area)
            }
            return scanout
        }
        try deviceLock.withLock {
            try restoreTransport(saved.transport, device: name)
            events = saved.events
            resources = restored
            scanouts = restoredScanouts
            for index in scanouts.indices {
                cursorChanged(index, scanouts[index].cursor.flatMap(Self.shape(of:)))
            }
        }
    }

    // MARK: - Display

    // A scanout as a display shows it; scanout 0 is the device's own properties.
    func display(_ index: Int) -> any PresentedDisplay {
        index == 0 ? self : VirtioGPUScanout(gpu: self, index: index)
    }

    // What scanout 0 shows.
    func image() -> CGImage? {
        image(of: 0)
    }

    func image(cursor: Bool) -> CGImage? {
        image(of: 0, cursor: cursor)
    }

    // What a scanout shows, with its cursor drawn on it when it has one and `cursor` asks for it: the window leaves it
    // out while the Mac's pointer wears it (ADR-0226). Nil until the guest's driver sets the scanout up.
    func image(of index: Int, cursor: Bool = true) -> CGImage? {
        let (frame, pointer) = deviceLock.withLock { () -> (CGImage?, Cursor?) in
            guard let shown = scanouts[index].shown, let resource = resources[shown.resource] else { return (nil, nil) }
            return (Self.image(of: resource, in: shown.rectangle, alpha: false), cursor ? scanouts[index].cursor : nil)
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
        size(of: 0)
    }

    func size(of index: Int) -> (width: Int, height: Int)? {
        deviceLock.withLock { scanouts[index].shown.map { ($0.rectangle.width, $0.rectangle.height) } }
    }

    // Windows shows black while it changes the mode: in the flush with which viogpudo sets the new scanout up, and in
    // its first present after that (ADR-0044). With `deviceLock` held.
    private func isDrawn(_ index: Int) -> Bool {
        scanouts[index].shown != nil && scanouts[index].isDrawn
    }

    var isDrawn: Bool { isDrawn(of: 0) }

    func isDrawn(of index: Int) -> Bool { deviceLock.withLock { isDrawn(index) } }

    var drawnSize: (width: Int, height: Int)? {
        drawnSize(of: 0)
    }

    func drawnSize(of index: Int) -> (width: Int, height: Int)? {
        deviceLock.withLock {
            isDrawn(index) ? scanouts[index].shown.map { ($0.rectangle.width, $0.rectangle.height) } : nil
        }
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

    var frameCount: Int { frameCount(of: 0) }

    func frameCount(of index: Int) -> Int { deviceLock.withLock { scanouts[index].frames } }

    var pictureCount: Int { pictureCount(of: 0) }

    func pictureCount(of index: Int) -> Int { deviceLock.withLock { scanouts[index].pictures } }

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

// A scanout after the first, as its display reads it.
final class VirtioGPUScanout: PresentedDisplay {
    let gpu: VirtioGPU
    let index: Int

    init(gpu: VirtioGPU, index: Int) {
        self.gpu = gpu
        self.index = index
    }

    func image() -> CGImage? { gpu.image(of: index) }
    func image(cursor: Bool) -> CGImage? { gpu.image(of: index, cursor: cursor) }
    var size: (width: Int, height: Int)? { gpu.size(of: index) }
    var isDrawn: Bool { gpu.isDrawn(of: index) }
    var drawnSize: (width: Int, height: Int)? { gpu.drawnSize(of: index) }
    var frameCount: Int { gpu.frameCount(of: index) }
    var pictureCount: Int { gpu.pictureCount(of: index) }
}

extension Data {
    // A little-endian integer at a byte offset from the start, whatever the data's own indices.
    func le<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
}
