import Darwin
import Foundation
import Metal
import os

public enum GPUQueue: Int, Sendable {
    case control = 0
    case cursor = 1
}

// The scanout's resource and the rectangle of it the guest shows; for a blob, the rectangle of its framebuffer, which
// the renderer holds a copy of from the last flush (ADR-0193). `format` is the resource's virgl format, which the
// window's layer follows (ADR-0206); a blob's copy is B8G8R8A8, or R10G10B10A2 for a blob of 10-bit pixels.
public struct GPUScanout: Equatable, Sendable {
    public var resource: UInt32
    public var rectangle: GPURectangle
    public var isCopy: Bool
    public var format: UInt32

    public init(resource: UInt32, rectangle: GPURectangle, isCopy: Bool = false, format: UInt32 = 1) {
        self.resource = resource
        self.rectangle = rectangle
        self.isCopy = isCopy
        self.format = format
    }
}

// A scanout's preferred size, which GET_DISPLAY_INFO tells, and its EDID, if any; whether a monitor is connected to
// it, and the place on the guest's desktop the host suggests for it, nil for side by side (ADR-0226).
public struct GPUDisplay: Equatable, Sendable {
    public var width: Int
    public var height: Int
    public var edid: [UInt8]?
    public var isConnected: Bool
    public var place: (x: Int, y: Int)?

    public init(width: Int, height: Int, edid: [UInt8]?, isConnected: Bool = true, place: (x: Int, y: Int)? = nil) {
        self.width = width
        self.height = height
        self.edid = edid
        self.isConnected = isConnected
        self.place = place
    }

    public static func == (left: GPUDisplay, right: GPUDisplay) -> Bool {
        left.width == right.width && left.height == right.height && left.edid == right.edid
            && left.isConnected == right.isConnected && left.place?.x == right.place?.x
            && left.place?.y == right.place?.y
    }
}

// A virtio GPU with the virgl capability sets (VIRTIO 1.4, 5.7) and a scanout for each display (ADR-0188); only the
// renderer's thread calls it, so nothing locks.
final class VirglDevice {
    private struct Resource {
        var description: GPUResourceDescription
        // What it counts against `GPULimits.resourceBytes`.
        var bytes: Int
        var backing: Backing?
        // A blob's, which a transfer sees as a buffer of its size.
        var blob: GPUBlob?
        // The capability set of the context that made the blob.
        var capset: UInt32 = 0
        // The guest sees its host memory in the host-visible region.
        var isMapped = false
    }

    // The vectors the renderer holds for a resource, and the regions that keep their memory mapped.
    private final class Backing {
        let vectors: UnsafeMutablePointer<iovec>
        let regions: [GPUMemoryRegion]
        // Where each region starts in the resource's bytes, laid end to end.
        let starts: [Int]

        init(_ regions: [GPUMemoryRegion]) {
            self.regions = regions
            vectors = UnsafeMutablePointer<iovec>.allocate(capacity: regions.count)
            var starts: [Int] = []
            starts.reserveCapacity(regions.count)
            var start = 0
            for (index, region) in regions.enumerated() {
                vectors[index] = iovec(iov_base: region.bytes, iov_len: region.length)
                starts.append(start)
                start += region.length
            }
            self.starts = starts
        }

        deinit {
            vectors.deallocate()
        }

        // `count` bytes from `offset` into `destination`; false past the regions' end.
        func read(at offset: Int, count: Int, into destination: UnsafeMutableRawPointer) -> Bool {
            guard offset >= 0 else { return false }
            // The last region that starts at or before the offset.
            var (low, high) = (0, starts.count)
            while high - low > 1 {
                let middle = (low + high) / 2
                if starts[middle] <= offset { low = middle } else { high = middle }
            }
            var (index, position, copied) = (low, offset, 0)
            while copied < count {
                guard index < regions.count else { return false }
                let within = position - starts[index]
                let length = min(regions[index].length - within, count - copied)
                if length > 0 {
                    (destination + copied).copyMemory(from: regions[index].bytes + within, byteCount: length)
                    copied += length
                    position += length
                }
                index += 1
            }
            return true
        }
    }

    private struct Context {
        var name: String
        var capset: UInt32
        var isLost = false
    }

    private struct Ring: Equatable {
        var context: UInt32
        var index: UInt8
    }

    // The guest's fence on a ring; the guest numbers its fences in order across every ring.
    private struct RingFence {
        var ring: Ring
        var fence: UInt64
    }

    // A fenced reply that waits for its fence and, on the device's timeline, for those before it; any reply that waits
    // for the host's answer.
    private final class Pending {
        // The renderer's id on the device's timeline.
        let fence: UInt32?
        let ring: RingFence?
        var isSignaled = false
        // Nil while the host maps or unmaps.
        var reply: Data?
        // What a reply that comes later answers.
        let header: GPURequest.Header
        let deliver: @Sendable (Data) -> Void

        init(
            fence: UInt32? = nil, ring: RingFence? = nil, reply: Data?, header: GPURequest.Header,
            deliver: @escaping @Sendable (Data) -> Void
        ) {
            self.fence = fence
            self.ring = ring
            self.reply = reply
            self.header = header
            self.deliver = deliver
        }

        var isReady: Bool { reply != nil && (isSignaled || (fence == nil && ring == nil)) }
    }

    // A control request that comes while the host maps or unmaps, which the requests before it may need done.
    private enum Held {
        case request(GPURequest, [GPUMemoryRegion]?, @Sendable (Data) -> Void)
        case refusal(GPURequest.Header, UInt32, @Sendable (Data) -> Void)
    }

    // What the host answers, on the renderer's thread.
    private enum HostAnswer: Sendable, CustomStringConvertible {
        case mapped(UInt32, cache: UInt32)
        case unmapped(UInt32, then: AfterUnmap)

        var description: String {
            switch self {
            case .mapped(let id, _): "a map of blob \(id)"
            case .unmapped(let id, _): "an unmap of blob \(id)"
            }
        }
    }

    private enum AfterUnmap: Sendable {
        case reply
        case destroy
        // A reset's or a stop's: nobody waits.
        case nothing
    }

    // The device on its way back from the host's answer to the renderer's thread.
    private final class Handle: @unchecked Sendable {
        weak var device: VirglDevice?
    }

    static let logger = Logger(subsystem: "com.osmates.OSMates", category: "gpu")
    // Renderer failures logged in full; the counter keeps the rest.
    static let loggedFailures = 32
    // The virtio GPU 2D formats (5.7.6.8), which are virgl's numbers too.
    static let formats2D: Set<UInt32> = [1, 2, 3, 4, 67, 68, 121, 134]
    // The formats of a scanout's blob the display copies as they lie: B8G8R8A8, B8G8R8X8, R8G8B8A8, R8G8B8X8, and
    // R10G10B10A2, which a Windows 3D driver scans out for a 10-bit mode.
    static let blobFormats: [UInt32: GPUPixelOrder] = [1: .bgra, 2: .bgra, 67: .rgba, 134: .rgba, 8: .rgb10a2]
    // The capability sets whose contexts the render server runs, each in a process of its own.
    static let serverCapsets: Set<UInt32> = [GPUProtocol.Capset.venus, GPUProtocol.Capset.direct3D]

    let renderer: any GPURenderer
    let limits: GPULimits
    // The capability sets offered, by GET_CAPSET_INFO's index.
    let capsets: [UInt32]
    private(set) var displays: [GPUDisplay]
    // A display the guest's driver has not read since it changed.
    private var displayUnread = false
    var displayRead: (() -> Void)?
    // A flushed frame, another scanout, or the cursor's new shape or place, once for each change of any scanout.
    var frameChanged: (() -> Void)?
    // What changed on each scanout, after `frameChanged`.
    var displayChanged: ((_ scanout: Int, GPUDisplayChange) -> Void)?
    // Each scanout's new cursor shape as the renderer read it, once for each UPDATE_CURSOR that names one; nil once the
    // scanout shows none, or one the renderer could not read (ADR-0226).
    var cursorShaped: ((_ scanout: Int, GPUCursorShape?) -> Void)?
    // What the driver took; without VIRGL only the 2D commands are the guest's, without RESOURCE_BLOB no blob ones.
    var features = GPUFeatures.unnegotiated
    // The host-visible region; MAP_BLOB has nothing to map into without one.
    var sharedMemory: (any GPUSharedMemory)? {
        didSet { mapped = sharedMemory.map { GPUMappedRanges(size: $0.size, alignment: $0.page) } }
    }
    private(set) var mapped: GPUMappedRanges?
    // Runs a job on the renderer's thread after those before it, never inside the call that asked: the host's answers
    // come back through it.
    var schedule: @Sendable (@escaping @Sendable () -> Void) -> Void = { $0() }
    private let handle = Handle()
    private var resources: [UInt32: Resource] = [:]
    private var contexts: [UInt32: Context] = [:]
    // What each scanout shows.
    private(set) var scanouts: [GPUScanout?]
    // Each scanout's own, as QEMU keeps one a scanout and Linux's virtio_gpu has a cursor plane an output (ADR-0226).
    private(set) var cursors: [GPUCursor?]
    // The device's timeline, in the guest's order.
    private var pending: [Pending] = []
    // Each ring's replies go once their own fence is signalled, whatever the other timelines do.
    private var ringPending: [Pending] = []
    // The request whose reply waits for the host's answer; there is one at most, as later requests are held.
    private var awaiting: Pending?
    private var hostOperations = 0
    // A stop makes the answers still to come no one's.
    private var epoch = 0
    private var held: [Held] = []
    // A reset waits for the host to unmap what the guest saw before the renderer lets the memory go.
    private(set) var isResetting = false
    // The renderer's last fence id; a test starts it near the wrap.
    var lastFence: UInt32 = 0
    private var stream: UnsafeMutableRawBufferPointer?
    // What each scanout that shows a blob shows of it, and the rows copied out of it before the renderer takes them.
    private var blobScanouts: [Int: GPUScanoutBlob] = [:]
    // Scanouts whose blob the renderer shows in place, which nothing copies.
    private var shownInPlace: Set<Int> = []
    private var staging: UnsafeMutableRawBufferPointer?
    private(set) var counters = GPUCounters()

    convenience init(
        renderer: any GPURenderer, width: Int, height: Int, edid: [UInt8]?, limits: GPULimits = .standard,
        hostVisible: Bool = false, direct3D: Bool = false
    ) {
        self.init(
            renderer: renderer, displays: [GPUDisplay(width: width, height: height, edid: edid)], limits: limits,
            hostVisible: hostVisible, direct3D: direct3D)
    }

    // A scanout for each display, 1 to 16. Venus and Direct3D map all a context's host-visible memory, so a device
    // without the region offers neither; Direct3D is a Windows driver's alone, for a device that `direct3D` lets.
    init(
        renderer: any GPURenderer, displays: [GPUDisplay], limits: GPULimits = .standard, hostVisible: Bool = false,
        direct3D: Bool = false
    ) {
        precondition((1...GPUProtocol.scanoutSlots).contains(displays.count), "a GPU of \(displays.count) scanouts")
        self.renderer = renderer
        self.displays = displays
        scanouts = Array(repeating: nil, count: displays.count)
        cursors = Array(repeating: nil, count: displays.count)
        self.limits = limits
        capsets = renderer.capsets.filter { capset in
            switch capset {
            case GPUProtocol.Capset.venus: hostVisible
            case GPUProtocol.Capset.direct3D: hostVisible && direct3D
            default: true
            }
        }
        renderer.fenceSignaled = { [unowned self] fence in fenceSignaled(fence) }
        renderer.contextFenceSignaled = { [unowned self] context, ring, fence in
            ringSignaled(Ring(context: context, index: ring), fence)
        }
        handle.device = self
    }

    deinit {
        renderer.fenceSignaled = nil
        renderer.contextFenceSignaled = nil
        stream?.deallocate()
        staging?.deallocate()
    }

    var isWaitingForFences: Bool { !pending.isEmpty || !ringPending.isEmpty }

    var scanout: GPUScanout? { scanouts[0] }

    // The size GET_DISPLAY_INFO tells from now on, and its EDID; the guest's driver reads them after a display event.
    func setDisplay(width: Int, height: Int, edid: [UInt8]?) {
        setDisplay(GPUDisplay(width: width, height: height, edid: edid), scanout: 0)
    }

    // A scanout the device lacks keeps nothing.
    func setDisplay(_ display: GPUDisplay, scanout index: Int) {
        guard displays.indices.contains(index) else { return }
        displays[index] = display
        displayUnread = true
    }

    var frame: GPUFrame { frame(of: 0) }

    // Each scanout shows its own cursor.
    func frame(of index: Int) -> GPUFrame {
        guard displays.indices.contains(index), let scanout = scanouts[index] else { return GPUFrame() }
        let shape = cursors[index].flatMap { cursor in
            resources[cursor.resource].map {
                GPUFrame.Cursor(
                    resource: cursor.resource, x: cursor.x, y: cursor.y, width: $0.description.width,
                    height: $0.description.height)
            }
        }
        return GPUFrame(scanout: scanout, cursor: shape, copy: scanout.isCopy ? index : nil)
    }

    // Without the cursor while the Mac's pointer wears it over the window (ADR-0226).
    func present(
        into texture: any MTLTexture, signal event: any MTLSharedEvent, value: UInt64, scanout index: Int = 0,
        cursor: Bool = true
    ) -> Bool {
        var frame = frame(of: index)
        if !cursor {
            frame.cursor = nil
        }
        guard renderer.present(frame, into: texture, signal: event, value: value) else {
            rendererFailed("a present of the display", context: nil)
            return false
        }
        return true
    }

    // Black without a scanout; nil when the renderer failed.
    func read(width: Int, height: Int, scanout index: Int = 0) -> GPUPixels? {
        guard (1...Int(GPULimits.largestSide)).contains(width), (1...Int(GPULimits.largestSide)).contains(height)
        else { return nil }
        var bytes = Data(count: width * height * 4)
        let frame = frame(of: index)
        guard frame.scanout != nil else { return GPUPixels(bytes: bytes, width: width, height: height) }
        let read = bytes.withUnsafeMutableBytes { renderer.read(frame, width: width, height: height, into: $0) }
        guard read else {
            rendererFailed("a read of the display", context: nil)
            return nil
        }
        return GPUPixels(bytes: bytes, width: width, height: height)
    }

    // Replies go to `deliver` in the guest's order of fenced requests, a ring's once its fence is signalled; a request
    // without a fence is answered at once, or once the host mapped or unmapped what it asked.
    func execute(
        _ request: GPURequest, on queue: GPUQueue, backing: [GPUMemoryRegion]? = nil,
        deliver: @escaping @Sendable (Data) -> Void
    ) {
        guard queue == .cursor || !isHolding else {
            held.append(.request(request, backing, deliver))
            return
        }
        run(request, on: queue, backing: backing, deliver: deliver)
    }

    // A request the transport could not decode, which still keeps its place among the fenced ones.
    func refuse(_ header: GPURequest.Header, with type: UInt32, deliver: @escaping @Sendable (Data) -> Void) {
        guard !isHolding else {
            held.append(.refusal(header, type, deliver))
            return
        }
        runRefusal(header, with: type, deliver: deliver)
    }

    private var isHolding: Bool { hostOperations > 0 || isResetting || !held.isEmpty }

    private func run(
        _ request: GPURequest, on queue: GPUQueue, backing: [GPUMemoryRegion]?,
        deliver: @escaping @Sendable (Data) -> Void
    ) {
        counters.requests += 1
        let reply = handle(request, on: queue, backing: backing)
        if let reply {
            noteRefusal(request.header.type, reply)
        }
        let entry = respond(to: request.header, with: reply, deliver: deliver)
        if reply == nil {
            awaiting = entry
        }
    }

    private func runRefusal(
        _ header: GPURequest.Header, with type: UInt32, deliver: @escaping @Sendable (Data) -> Void
    ) {
        counters.requests += 1
        refused(header.type, type)
        respond(to: header, with: GPUReply.header(type, for: header), deliver: deliver)
    }

    // Held requests run in order until one waits for the host again.
    private func runHeld() {
        while hostOperations == 0, !isResetting, !held.isEmpty {
            switch held.removeFirst() {
            case .request(let request, let backing, let deliver):
                run(request, on: .control, backing: backing, deliver: deliver)
            case .refusal(let header, let type, let deliver):
                runRefusal(header, with: type, deliver: deliver)
            }
        }
    }

    private func noteRefusal(_ command: UInt32, _ reply: Data) {
        let type = GPURequest.Header(reply).type
        if type >= GPUResponse.unspecified {
            refused(command, type)
        }
    }

    // MARK: - Fences

    private enum Timeline {
        case none
        case device
        case ring(Ring)
        // A ring index past the 64 a context has.
        case invalid
    }

    // A ring fence needs CONTEXT_INIT; without it the flag means nothing and the fence is the device's.
    private func timeline(of header: GPURequest.Header) -> Timeline {
        guard header.isFenced else { return .none }
        guard header.isOnRing, features.contains(.contextInit) else { return .device }
        guard Int(header.ringIndex) < GPUProtocol.rings else { return .invalid }
        return .ring(Ring(context: header.context, index: header.ringIndex))
    }

    @discardableResult
    private func respond(
        to header: GPURequest.Header, with reply: Data?, deliver: @escaping @Sendable (Data) -> Void
    ) -> Pending {
        let entry: Pending
        switch timeline(of: header) {
        case .none:
            entry = Pending(reply: reply, header: header, deliver: deliver)
            if let reply {
                deliver(reply)
            }
            return entry
        case .device:
            lastFence = lastFence == UInt32.max ? 1 : lastFence + 1
            if renderer.createFence(lastFence) {
                counters.fencesCreated += 1
                entry = Pending(fence: lastFence, reply: reply, header: header, deliver: deliver)
                pending.append(entry)
            } else {
                rendererFailed("a fence", context: nil)
                entry = unfenced(header, deliver: deliver)
            }
        case .ring(let ring):
            if contexts[ring.context] == nil {
                entry = unfenced(header, deliver: deliver)
            } else if renderer.createContextFence(header.fence, context: ring.context, ring: ring.index) {
                counters.fencesCreated += 1
                entry = Pending(
                    ring: RingFence(ring: ring, fence: header.fence), reply: reply, header: header, deliver: deliver)
                ringPending.append(entry)
            } else {
                rendererFailed("a fence on ring \(ring.index)", context: nil)
                entry = unfenced(header, deliver: deliver)
            }
        case .invalid:
            entry = unfenced(header, deliver: deliver)
        }
        flush()
        return entry
    }

    // Its work may still run: the reply does not claim the fence, and goes after those before it.
    private func unfenced(_ header: GPURequest.Header, deliver: @escaping @Sendable (Data) -> Void) -> Pending {
        var header = header
        header.flags &= ~(GPUProtocol.fenceFlag | GPUProtocol.ringFlag)
        let reply = GPUReply.header(GPUResponse.unspecified, for: header)
        let entry = Pending(reply: reply, header: header, deliver: deliver)
        pending.append(entry)
        return entry
    }

    func poll() {
        renderer.poll()
    }

    // Each fence signalled covers those before it; ids wrap, so an earlier one is less than 2^31 behind.
    private func fenceSignaled(_ fence: UInt32) {
        for entry in pending where !entry.isSignaled {
            guard let own = entry.fence else { continue }
            guard Int32(bitPattern: own &- fence) <= 0 else { break }
            entry.isSignaled = true
            counters.fencesCompleted += 1
        }
        flush()
    }

    // One fence signalled covers the ring's earlier ones.
    private func ringSignaled(_ ring: Ring, _ fence: UInt64) {
        for entry in ringPending where !entry.isSignaled {
            guard let own = entry.ring, own.ring == ring, own.fence <= fence else { continue }
            entry.isSignaled = true
            counters.fencesCompleted += 1
        }
        flush()
    }

    // What waits no longer goes: the device's timeline in the guest's order, each ring's reply on its own.
    private func flush() {
        let done = pending.firstIndex { !$0.isReady } ?? pending.count
        let ready = Array(pending.prefix(done)) + ringPending.filter(\.isReady)
        if done > 0 {
            pending.removeFirst(done)
        }
        ringPending.removeAll(where: \.isReady)
        counters.pendingFences = pending.count + ringPending.count
        for entry in ready {
            guard let reply = entry.reply else { continue }
            entry.deliver(reply)
        }
    }

    // MARK: - Reset

    // Drops the replies still waiting, as the queues they came from are gone, and lets go of the guest's memory at
    // once; the renderer lets go of the rest once the host unmapped what the guest saw, and requests wait till then.
    func reset() {
        dropWaiting()
        letGoOfBackings()
        if !isResetting {
            for (id, resource) in resources where resource.isMapped {
                unmap(id, then: .nothing)
            }
            // A map the host has not answered yet is unmapped once it answers.
            isResetting = hostOperations > 0
        }
        forget()
        counters.resets += 1
        if !isResetting {
            finishReset()
        }
    }

    // The machine stopped: the guest runs no more, so the renderer lets go without waiting for the host.
    func stop() {
        epoch += 1
        dropWaiting()
        letGoOfBackings()
        if let memory = sharedMemory, let ranges = mapped {
            for entry in ranges.entries {
                memory.unmap(at: entry.start, length: entry.end - entry.start) { _ in }
            }
        }
        hostOperations = 0
        forget()
        finishReset()
    }

    private func dropWaiting() {
        pending.removeAll()
        ringPending.removeAll()
        awaiting = nil
        held.removeAll()
    }

    private func letGoOfBackings() {
        for (id, resource) in resources where resource.backing != nil {
            renderer.detachBacking(fromResource: id)
            resources[id]?.backing = nil
        }
    }

    private func forget() {
        for index in blobScanouts.keys {
            renderer.dropCopy(ofScanout: index)
        }
        blobScanouts.removeAll()
        shownInPlace.removeAll()
        resources.removeAll()
        contexts.removeAll()
        scanouts = Array(repeating: nil, count: displays.count)
        let shapes = cursors.indices.filter { cursors[$0] != nil }
        cursors = Array(repeating: nil, count: displays.count)
        changed(displays.indices.map { ($0, .scanout(nil)) })
        for index in shapes {
            cursorShaped?(index, nil)
        }
        counters.pendingFences = 0
        counters.resources = 0
        counters.resourceBytes = 0
        counters.contexts = 0
        counters.serverContexts = 0
        counters.backingEntries = 0
    }

    private func finishReset() {
        for id in mapped?.resources ?? [] {
            renderer.unmapBlob(id)
        }
        mapped?.removeAll()
        counters.mappedBytes = 0
        renderer.reset()
        isResetting = false
        runHeld()
    }

    // MARK: - Commands

    // Nil when the reply waits for the host's answer.
    private func handle(_ request: GPURequest, on queue: GPUQueue, backing: [GPUMemoryRegion]?) -> Data? {
        let header = request.header
        func reply(_ type: UInt32) -> Data { GPUReply.header(type, for: header) }
        if case .invalid = timeline(of: header) {
            return reply(GPUResponse.invalidParameter)
        }
        switch (queue, request.command) {
        case (.cursor, .updateCursor(let cursor)), (.cursor, .moveCursor(let cursor)):
            let isUpdate = if case .updateCursor = request.command { true } else { false }
            return reply(setCursor(cursor, shape: isUpdate))
        case (.cursor, _), (.control, .updateCursor), (.control, .moveCursor):
            return reply(GPUResponse.unspecified)
        case (.control, let command):
            if !features.contains(.virgl), command.needsVirgl {
                return reply(GPUResponse.unspecified)
            }
            if !features.contains(.resourceBlob), command.needsBlob {
                return reply(GPUResponse.unspecified)
            }
            return control(command, header: header, backing: backing)
        }
    }

    private func control(_ command: GPUCommand, header: GPURequest.Header, backing: [GPUMemoryRegion]?) -> Data? {
        func reply(_ type: UInt32) -> Data { GPUReply.header(type, for: header) }
        switch command {
        case .getDisplayInfo:
            if displayUnread {
                displayUnread = false
                displayRead?()
            }
            return GPUReply.displayInfo(for: header, scanouts: Self.modes(of: displays))
        case .getEDID(let scanout):
            guard let index = scanoutIndex(scanout) else { return reply(GPUResponse.invalidScanout) }
            guard let edid = displays[index].edid else { return reply(GPUResponse.unspecified) }
            return GPUReply.edid(for: header, edid)
        case .getCapsetInfo(let index):
            guard index < capsets.count else { return reply(GPUResponse.invalidParameter) }
            let id = capsets[Int(index)]
            let capset = renderer.capset(id)
            return GPUReply.capsetInfo(
                for: header, id: id, version: capset.version, size: UInt32(clamping: capset.size))
        case .getCapset(let id, let version):
            guard capsets.contains(id) else { return reply(GPUResponse.invalidParameter) }
            let capset = renderer.capset(id)
            guard (1...GPULimits.largestCapset).contains(capset.size), version <= capset.version else {
                return reply(GPUResponse.invalidParameter)
            }
            var data = reply(GPUResponse.capset)
            let start = data.count
            data.append(Data(count: capset.size))
            data.withUnsafeMutableBytes { bytes in
                renderer.fillCapset(
                    id, version: version, into: UnsafeMutableRawBufferPointer(rebasing: bytes[start...]))
            }
            return data
        case .resourceCreate2D(let id, let format, let width, let height):
            guard Self.formats2D.contains(format), (1...GPULimits.largestSide).contains(width),
                (1...GPULimits.largestSide).contains(height)
            else { return reply(GPUResponse.invalidParameter) }
            // As QEMU's virgl mode makes it: a render target whose first row is the top.
            let description = GPUResourceDescription(
                resource: id, target: 2, format: format, bind: 1 << 1, width: width, height: height, flags: 1)
            return reply(createResource(description, bytes: Int(width) * Int(height) * 4))
        case .resourceCreate3D(let description):
            guard let bytes = Self.largestBytes(of: description) else { return reply(GPUResponse.invalidParameter) }
            return reply(createResource(description, bytes: bytes))
        case .resourceCreateBlob(let blob, let entries):
            return reply(createBlob(blob, entries: entries.count, context: header.context, backing: backing))
        case .resourceUnref(let id):
            guard let resource = resources[id] else { return reply(GPUResponse.invalidResource) }
            // The renderer lets the memory go once the guest no longer sees it.
            if resource.isMapped {
                unmap(id, then: .destroy)
                return nil
            }
            destroyResource(id)
            return reply(GPUResponse.noData)
        case .attachBacking(let id, _):
            guard resources[id]?.blob == nil else { return reply(GPUResponse.unspecified) }
            return reply(attachBacking(backing, to: id))
        case .detachBacking(let id):
            guard resources[id] != nil else { return reply(GPUResponse.invalidResource) }
            detachBacking(id)
            return reply(GPUResponse.noData)
        case .resourceMapBlob(let id, let offset):
            return mapBlob(id, at: offset, header: header)
        case .resourceUnmapBlob(let id):
            guard let resource = resources[id] else { return reply(GPUResponse.invalidResource) }
            guard resource.isMapped else { return reply(GPUResponse.unspecified) }
            unmap(id, then: .reply)
            return nil
        case .setScanout(let rectangle, let scanoutID, let id):
            guard let index = scanoutIndex(scanoutID) else { return reply(GPUResponse.invalidScanout) }
            guard id != 0 else {
                stopCopying(onScanout: index)
                scanouts[index] = nil
                changed([(index, .scanout(nil))])
                return reply(GPUResponse.noData)
            }
            guard let resource = resources[id] else { return reply(GPUResponse.invalidResource) }
            guard Self.isShown(resource.description),
                rectangle.fits(width: resource.description.width, height: resource.description.height)
            else {
                return reply(GPUResponse.invalidParameter)
            }
            stopCopying(onScanout: index)
            let shown = GPUScanout(resource: id, rectangle: rectangle, format: resource.description.format)
            scanouts[index] = shown
            changed([(index, .scanout(shown))])
            return reply(GPUResponse.noData)
        case .setScanoutBlob(let layout):
            return reply(setScanout(layout))
        case .resourceFlush(let rectangle, let id):
            guard resources[id] != nil else { return reply(GPUResponse.invalidResource) }
            // Every scanout that shows part of the resource the rectangle meets, as QEMU's does (5.7.6.8).
            let reached = displays.indices.filter { index in
                scanouts[index].map { $0.resource == id && $0.rectangle.meets(rectangle) } ?? false
            }
            for index in reached
            where blobScanouts[index] != nil && !shownInPlace.contains(index) && !copyBlob(onScanout: index) {
                rendererFailed("a copy of a scanout's blob", context: nil)
            }
            if !reached.isEmpty {
                counters.flushes += 1
                changed(reached.map { ($0, .flushed) })
            }
            return reply(GPUResponse.noData)
        case .transferToHost2D(let rectangle, let offset, let id):
            guard let resource = resources[id] else { return reply(GPUResponse.invalidResource) }
            guard resource.backing != nil else { return reply(GPUResponse.unspecified) }
            guard rectangle.fits(width: resource.description.width, height: resource.description.height) else {
                return reply(GPUResponse.invalidParameter)
            }
            let transfer = GPUTransfer(
                box: GPUBox(
                    x: rectangle.x, y: rectangle.y, z: 0, width: rectangle.width, height: rectangle.height, depth: 1),
                offset: offset, resource: id, level: 0, stride: 0, layerStride: 0)
            guard renderer.transfer(transfer, context: 0, toHost: true) else {
                rendererFailed("a 2D transfer", context: nil)
                return reply(GPUResponse.invalidParameter)
            }
            return reply(GPUResponse.noData)
        case .transferToHost3D(let transfer), .transferFromHost3D(let transfer):
            let context = header.context
            guard context == 0 || contexts[context] != nil else { return reply(GPUResponse.invalidContext) }
            guard let resource = resources[transfer.resource] else { return reply(GPUResponse.invalidResource) }
            guard resource.backing != nil else { return reply(GPUResponse.unspecified) }
            guard Self.box(transfer.box, level: transfer.level, fits: resource.description) else {
                return reply(GPUResponse.invalidParameter)
            }
            let toHost = if case .transferToHost3D = command { true } else { false }
            guard renderer.transfer(transfer, context: context, toHost: toHost) else {
                rendererFailed("a 3D transfer", context: context)
                return reply(GPUResponse.invalidParameter)
            }
            return reply(GPUResponse.noData)
        case .contextCreate(let contextInit, let name):
            let id = header.context
            guard id != 0, contexts[id] == nil else { return reply(GPUResponse.invalidContext) }
            // A capability set needs CONTEXT_INIT, and one of those offered; no flag is defined beyond it.
            let capset = contextInit & GPUProtocol.Capset.mask
            guard contextInit == capset, capset == 0 || (features.contains(.contextInit) && capsets.contains(capset))
            else { return reply(GPUResponse.invalidParameter) }
            let inServer = Self.serverCapsets.contains(capset)
            guard !inServer || takesServerContexts else { return reply(GPUResponse.invalidParameter) }
            guard contexts.count < limits.contexts, !inServer || counters.serverContexts < limits.serverContexts else {
                return reply(GPUResponse.outOfMemory)
            }
            guard renderer.createContext(id, name: name, capset: capset) else {
                rendererFailed("a context", context: nil)
                return reply(GPUResponse.unspecified)
            }
            contexts[id] = Context(name: Self.printable(name), capset: capset)
            counters.contexts = contexts.count
            counters.serverContexts += inServer ? 1 : 0
            return reply(GPUResponse.noData)
        case .contextDestroy:
            let id = header.context
            guard let context = contexts.removeValue(forKey: id) else { return reply(GPUResponse.invalidContext) }
            renderer.destroyContext(id)
            counters.contexts = contexts.count
            counters.serverContexts -= Self.serverCapsets.contains(context.capset) ? 1 : 0
            // Its rings' fences went with it, so their replies go now.
            for entry in ringPending where entry.ring?.ring.context == id {
                entry.isSignaled = true
            }
            flush()
            return reply(GPUResponse.noData)
        case .contextAttachResource(let id), .contextDetachResource(let id):
            guard contexts[header.context] != nil else { return reply(GPUResponse.invalidContext) }
            guard resources[id] != nil else { return reply(GPUResponse.invalidResource) }
            if case .contextAttachResource = command {
                renderer.attach(resource: id, toContext: header.context)
            } else {
                renderer.detach(resource: id, fromContext: header.context)
            }
            return reply(GPUResponse.noData)
        case .submit3D(let commands):
            guard let context = contexts[header.context] else { return reply(GPUResponse.invalidContext) }
            guard !commands.isEmpty else { return reply(GPUResponse.noData) }
            guard !context.isLost else { return reply(GPUResponse.unspecified) }
            return reply(submit(commands, to: header.context))
        case .updateCursor, .moveCursor:
            return reply(GPUResponse.unspecified)
        }
    }

    // Venus and Direct3D map all a context's host-visible memory on the region's pages: those of the Mac only a driver
    // that took BLOB_ALIGNMENT keeps to, and 4 KiB ones any driver does.
    private var takesServerContexts: Bool {
        guard features.isSuperset(of: .serverContexts), let sharedMemory else { return false }
        return features.contains(.blobAlignment) || sharedMemory.page <= GPUProtocol.driverPage
    }

    private func createResource(_ description: GPUResourceDescription, bytes largest: Int) -> UInt32 {
        let id = description.resource
        guard id != 0, resources[id] == nil else { return GPUResponse.invalidResource }
        // The largest bounds what the renderer allocates before it says how much it took.
        guard resources.count < limits.resources, largest <= limits.resourceBytes else {
            return GPUResponse.outOfMemory
        }
        guard renderer.createResource(description) else {
            rendererFailed("a resource", context: nil)
            return GPUResponse.unspecified
        }
        // The renderer's own size of a row, which the format sets, replaces the largest one.
        let bytes = renderer.rowBytes(ofResource: id).flatMap { Self.bytes(of: description, rowBytes: $0) } ?? largest
        guard bytes <= limits.resourceBytes - counters.resourceBytes else {
            renderer.destroyResource(id)
            return GPUResponse.outOfMemory
        }
        resources[id] = Resource(description: description, bytes: bytes)
        counters.resources = resources.count
        counters.resourceBytes += bytes
        return GPUResponse.noData
    }

    // Host memory counts against the resources' bytes, guest memory against the backing entries.
    private func createBlob(_ blob: GPUBlob, entries: Int, context: UInt32, backing regions: [GPUMemoryRegion]?)
        -> UInt32
    {
        let id = blob.resource
        guard id != 0, resources[id] == nil else { return GPUResponse.invalidResource }
        guard let memory = GPUBlob.Memory(rawValue: blob.memory), blob.size > 0,
            blob.flags & ~GPUBlob.knownFlags == 0
        else { return GPUResponse.invalidParameter }
        // A driver that took BLOB_ALIGNMENT promised the region's page, which the device's configuration tells.
        let alignment = sharedMemory?.page ?? UInt64(GPUProtocol.blobAlignment)
        if features.contains(.blobAlignment), blob.size % alignment != 0 {
            return GPUResponse.invalidParameter
        }
        if memory.isHost {
            guard contexts[context] != nil else { return GPUResponse.invalidContext }
        }
        var backing: Backing?
        if memory.isGuest {
            guard let regions, !regions.isEmpty else { return GPUResponse.invalidParameter }
            let length = regions.reduce(UInt64(0)) { $0 + UInt64($1.length) }
            guard length >= blob.size else { return GPUResponse.invalidParameter }
            guard regions.count <= limits.backingEntries - counters.backingEntries else {
                return GPUResponse.outOfMemory
            }
            backing = Backing(regions)
        } else {
            guard entries == 0 else { return GPUResponse.invalidParameter }
        }
        let bytes = memory.isHost ? Int(clamping: blob.size) : 0
        guard resources.count < limits.resources, bytes <= limits.resourceBytes - counters.resourceBytes else {
            return GPUResponse.outOfMemory
        }
        let created = renderer.createBlob(
            blob, context: context, vectors: backing?.vectors, count: backing?.regions.count ?? 0)
        guard created else {
            rendererFailed("a blob", context: nil)
            return GPUResponse.unspecified
        }
        let description = GPUResourceDescription(
            resource: id, target: 0, format: 0, bind: 0, width: UInt32(clamping: blob.size), height: 1)
        let capset = contexts[context]?.capset ?? 0
        resources[id] = Resource(description: description, bytes: bytes, backing: backing, blob: blob, capset: capset)
        counters.resources = resources.count
        counters.resourceBytes += bytes
        counters.backingEntries += backing?.regions.count ?? 0
        return GPUResponse.noData
    }

    private func destroyResource(_ id: UInt32) {
        detachBacking(id)
        renderer.destroyResource(id)
        if let resource = resources.removeValue(forKey: id) {
            counters.resourceBytes -= resource.bytes
        }
        counters.resources = resources.count
        var gone: [(Int, GPUDisplayChange)] = displays.indices.filter { scanouts[$0]?.resource == id }.map {
            ($0, .scanout(nil))
        }
        for (index, _) in gone {
            stopCopying(onScanout: index)
            scanouts[index] = nil
        }
        for index in cursors.indices where cursors[index]?.resource == id {
            cursors[index] = nil
            gone.append((index, .cursor))
            cursorShaped?(index, nil)
        }
        changed(gone)
    }

    // Each change once, in order; nothing when none came.
    private func changed(_ changes: [(scanout: Int, change: GPUDisplayChange)]) {
        var told: [(scanout: Int, change: GPUDisplayChange)] = []
        for entry in changes where displays.indices.contains(entry.scanout) {
            if !told.contains(where: { $0.scanout == entry.scanout && $0.change == entry.change }) {
                told.append(entry)
            }
        }
        guard !told.isEmpty else { return }
        frameChanged?()
        for entry in told {
            displayChanged?(entry.scanout, entry.change)
        }
    }

    private func scanoutIndex(_ id: UInt32) -> Int? {
        id < UInt32(displays.count) ? Int(id) : nil
    }

    // Each connected scanout at the place the host suggests, else side by side from scanout 0 at the origin, as a
    // desktop of monitors in a row starts; a scanout without a monitor is not enabled.
    static func modes(of displays: [GPUDisplay]) -> [GPUScanoutMode] {
        var x = 0
        return displays.map { display in
            guard display.isConnected else {
                return GPUScanoutMode(x: 0, y: 0, width: display.width, height: display.height, enabled: false)
            }
            defer { x += display.width }
            let place = display.place ?? (x, 0)
            return GPUScanoutMode(x: place.x, y: place.y, width: display.width, height: display.height)
        }
    }

    // Nil regions: an entry the transport could not map.
    private func attachBacking(_ regions: [GPUMemoryRegion]?, to id: UInt32) -> UInt32 {
        guard let resource = resources[id] else { return GPUResponse.invalidResource }
        guard resource.backing == nil else { return GPUResponse.unspecified }
        guard let regions, !regions.isEmpty else { return GPUResponse.invalidParameter }
        guard regions.count <= limits.backingEntries - counters.backingEntries else { return GPUResponse.outOfMemory }
        let backing = Backing(regions)
        guard renderer.attachBacking(backing.vectors, count: regions.count, toResource: id) else {
            rendererFailed("a backing", context: nil)
            return GPUResponse.unspecified
        }
        resources[id]?.backing = backing
        counters.backingEntries += regions.count
        return GPUResponse.noData
    }

    // The renderer lets go of the vectors before they are freed.
    private func detachBacking(_ id: UInt32) {
        guard let backing = resources[id]?.backing else { return }
        renderer.detachBacking(fromResource: id)
        resources[id]?.backing = nil
        counters.backingEntries -= backing.regions.count
    }

    // The renderer reads the stream in words, from one aligned copy; it bounds what the stream makes it hold.
    private func submit(_ commands: Data, to context: UInt32) -> UInt32 {
        if (stream?.count ?? 0) < commands.count {
            stream?.deallocate()
            stream = UnsafeMutableRawBufferPointer.allocate(byteCount: commands.count, alignment: 16)
        }
        guard let stream else { return GPUResponse.unspecified }
        commands.withUnsafeBytes { stream.copyMemory(from: $0) }
        guard renderer.submit(UnsafeRawBufferPointer(rebasing: stream[0..<commands.count]), toContext: context) else {
            rendererFailed("commands", context: context)
            return GPUResponse.invalidParameter
        }
        return GPUResponse.noData
    }

    // An update or a move names its scanout and changes that scanout's cursor alone: a guest that hides one output's
    // cursor after it set another's keeps the other shown (ADR-0226).
    private func setCursor(_ cursor: GPUCursor, shape: Bool) -> UInt32 {
        guard let index = scanoutIndex(cursor.scanout) else { return GPUResponse.invalidScanout }
        guard shape else {
            guard cursors[index] != nil else { return GPUResponse.noData }
            cursors[index]?.x = cursor.x
            cursors[index]?.y = cursor.y
            changed([(index, .cursor)])
            return GPUResponse.noData
        }
        guard cursor.resource != 0 else {
            cursors[index] = nil
            changed([(index, .cursor)])
            cursorShaped?(index, nil)
            return GPUResponse.noData
        }
        guard let resource = resources[cursor.resource] else { return GPUResponse.invalidResource }
        guard Self.isShown(resource.description) else { return GPUResponse.invalidParameter }
        cursors[index] = cursor
        changed([(index, .cursor)])
        cursorShaped?(index, readShape(of: cursor, resource.description))
        return GPUResponse.noData
    }

    // VIRTIO's cursor is 64 x 64; a larger one, or a read that failed, gives no shape, and the frames keep it drawn in.
    static let largestCursor: UInt32 = 64

    // The cursor's resource as a frame of its own size, without a cursor, read once for the Mac's pointer.
    private func readShape(of cursor: GPUCursor, _ description: GPUResourceDescription) -> GPUCursorShape? {
        let (width, height) = (description.width, description.height)
        guard (1...Self.largestCursor).contains(width), (1...Self.largestCursor).contains(height) else { return nil }
        let rectangle = GPURectangle(x: 0, y: 0, width: width, height: height)
        let frame = GPUFrame(
            scanout: GPUScanout(resource: cursor.resource, rectangle: rectangle, format: description.format))
        var bytes = Data(count: Int(width * height) * 4)
        let read = bytes.withUnsafeMutableBytes {
            renderer.read(frame, width: Int(width), height: Int(height), into: $0)
        }
        guard read else { return nil }
        return GPUCursorShape(
            pixels: GPUPixels(bytes: bytes, width: Int(width), height: Int(height)), hotX: Int(cursor.hotX),
            hotY: Int(cursor.hotY))
    }

    // The newest cursor a scanout shows, for the machine's pointer.
    func cursor(onScanout index: Int) -> GPUCursor? {
        cursors.indices.contains(index) ? cursors[index] : nil
    }

    // What the display draws from: a 2D texture of one layer and one sample, which a scanout and a cursor are.
    static func isShown(_ description: GPUResourceDescription) -> Bool {
        description.target == 2 && description.arraySize == 1 && description.samples <= 1
    }

    // MARK: - Scanouts of blobs (ADR-0193)

    // A blob in a linear layout of one plane, in guest memory or in host memory the worker reads, as a Venus driver
    // that scans out its own memory sets it up. Host memory the renderer reads in place is shown as it lies and never
    // copied; any other has its rectangle copied for the renderer now and at each flush that reaches it. The display
    // draws either as it draws a resource.
    private func setScanout(_ layout: GPUScanoutBlob) -> UInt32 {
        guard let index = scanoutIndex(layout.scanout) else { return GPUResponse.invalidScanout }
        guard layout.resource != 0 else {
            stopCopying(onScanout: index)
            scanouts[index] = nil
            changed([(index, .scanout(nil))])
            return GPUResponse.noData
        }
        guard let resource = resources[layout.resource] else { return GPUResponse.invalidResource }
        guard let blob = resource.blob, let order = Self.blobFormats[layout.format], Self.fits(layout, in: blob.size)
        else {
            return GPUResponse.invalidParameter
        }
        let previous = blobScanouts[index]
        let wasInPlace = shownInPlace.contains(index)
        blobScanouts[index] = layout
        guard show(onScanout: index) || copyBlob(onScanout: index) else {
            blobScanouts[index] = previous
            if wasInPlace {
                shownInPlace.insert(index)
            }
            return GPUResponse.unspecified
        }
        let shown = GPUScanout(
            resource: layout.resource, rectangle: layout.rectangle, isCopy: true,
            format: order == .rgb10a2 ? layout.format : 1)
        scanouts[index] = shown
        changed([(index, .scanout(shown))])
        return GPUResponse.noData
    }

    // The shown rectangle inside the framebuffer, and the framebuffer's last shown byte inside the blob.
    static func fits(_ layout: GPUScanoutBlob, in size: UInt64) -> Bool {
        let rectangle = layout.rectangle
        guard (1...GPULimits.largestCopiedSide).contains(rectangle.width),
            (1...GPULimits.largestCopiedSide).contains(rectangle.height),
            UInt64(rectangle.width) * UInt64(rectangle.height) <= GPULimits.largestCopiedPixels,
            rectangle.fits(width: layout.width, height: layout.height)
        else { return false }
        let stride = UInt64(layout.strides[0])
        guard stride >= UInt64(layout.width) * 4 else { return false }
        let end =
            UInt64(layout.offsets[0]) + (UInt64(rectangle.y) + UInt64(rectangle.height) - 1) * stride
            + (UInt64(rectangle.x) + UInt64(rectangle.width)) * 4
        return end <= size
    }

    // Host memory the renderer reads in place needs no copy, now or at a flush.
    private func show(onScanout index: Int) -> Bool {
        shownInPlace.remove(index)
        guard let layout = blobScanouts[index], let resource = resources[layout.resource], let blob = resource.blob,
            let order = Self.blobFormats[layout.format], GPUBlob.Memory(rawValue: blob.memory)?.isHost == true
        else { return false }
        let rectangle = layout.rectangle
        let stride = Int(layout.strides[0])
        guard
            renderer.show(
                blob: layout.resource, length: Int(blob.size),
                offset: Int(layout.offsets[0]) + Int(rectangle.y) * stride + Int(rectangle.x) * 4, rowBytes: stride,
                width: Int(rectangle.width), height: Int(rectangle.height), order: order, onScanout: index)
        else { return false }
        shownInPlace.insert(index)
        return true
    }

    // The scanout's rectangle of its blob, row by row, into the renderer's copy; false when the blob's memory is none
    // the worker reads or the renderer failed.
    private func copyBlob(onScanout index: Int) -> Bool {
        guard let layout = blobScanouts[index], let resource = resources[layout.resource], let blob = resource.blob,
            let order = Self.blobFormats[layout.format], let memory = GPUBlob.Memory(rawValue: blob.memory)
        else { return false }
        let rectangle = layout.rectangle
        let (width, height) = (Int(rectangle.width), Int(rectangle.height))
        let (rowBytes, stride) = (width * 4, Int(layout.strides[0]))
        let start = Int(layout.offsets[0]) + Int(rectangle.y) * stride + Int(rectangle.x) * 4
        let buffer = stagingBuffer(rowBytes * height)
        guard let destination = buffer.baseAddress else { return false }
        if memory.isHost, let bytes = renderer.displayBytes(ofBlob: layout.resource, length: Int(blob.size)) {
            for row in 0..<height {
                (destination + row * rowBytes).copyMemory(from: bytes + start + row * stride, byteCount: rowBytes)
            }
        } else if memory.isGuest, let backing = resource.backing {
            for row in 0..<height {
                guard backing.read(at: start + row * stride, count: rowBytes, into: destination + row * rowBytes)
                else { return false }
            }
        } else {
            Self.logger.notice(
                "Scanout \(index, privacy: .public) shows blob \(layout.resource, privacy: .public), whose memory the display cannot read"
            )
            return false
        }
        return renderer.copy(
            UnsafeRawBufferPointer(rebasing: buffer[0..<rowBytes * height]), toScanout: index, width: width,
            height: height, order: order)
    }

    private func stopCopying(onScanout index: Int) {
        shownInPlace.remove(index)
        guard blobScanouts.removeValue(forKey: index) != nil else { return }
        renderer.dropCopy(ofScanout: index)
    }

    // At least `count` bytes, kept for the next copy.
    private func stagingBuffer(_ count: Int) -> UnsafeMutableRawBufferPointer {
        if let staging, staging.count >= count { return staging }
        staging?.deallocate()
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: count, alignment: 16)
        staging = buffer
        return buffer
    }

    // MARK: - Host-visible memory

    // The guest sees the blob once the host mapped it, which the reply waits for; the guest picks the offset.
    private func mapBlob(_ id: UInt32, at offset: UInt64, header: GPURequest.Header) -> Data? {
        func reply(_ type: UInt32) -> Data { GPUReply.header(type, for: header) }
        guard let memory = sharedMemory, let ranges = mapped else { return reply(GPUResponse.unspecified) }
        guard let resource = resources[id] else { return reply(GPUResponse.invalidResource) }
        guard let blob = resource.blob, blob.isMappable else { return reply(GPUResponse.invalidParameter) }
        guard !resource.isMapped else { return reply(GPUResponse.unspecified) }
        if let refusal = ranges.refusal(offset: offset, length: blob.size) {
            Self.logger.debug(
                "A map of blob \(id, privacy: .public) at \(offset, privacy: .public) was refused: \(refusal.description, privacy: .public)"
            )
            return reply(GPUResponse.invalidParameter)
        }
        guard ranges.bytes + blob.size <= UInt64(limits.mappedBytes) else { return reply(GPUResponse.outOfMemory) }
        guard let mapping = renderer.mapBlob(id, length: Int(blob.size), capset: resource.capset) else {
            rendererFailed("a map of blob \(id)", context: nil)
            return reply(GPUResponse.unspecified)
        }
        // The Mac maps whole pages into the guest, and Linux maps a blob only with a cache mode it knows.
        guard UInt(bitPattern: mapping.bytes) % UInt(GPUProtocol.blobAlignment) == 0,
            mapping.length >= Int(blob.size), GPUProtocol.cacheModes.contains(mapping.cache)
        else {
            renderer.unmapBlob(id)
            counters.rendererErrors += 1
            Self.logger.error(
                "Blob \(id, privacy: .public)'s memory is off the Mac's pages, short or without a cache mode")
            return reply(GPUResponse.unspecified)
        }
        do {
            try mapped?.insert(resource: id, offset: offset, length: blob.size)
        } catch {
            renderer.unmapBlob(id)
            return reply(GPUResponse.invalidParameter)
        }
        counters.mappedBytes = Int(mapped?.bytes ?? 0)
        hostOperations += 1
        let answer = whenHostAnswers(.mapped(id, cache: mapping.cache))
        memory.map(mapping.bytes, at: offset, length: blob.size, done: answer)
        return nil
    }

    // From the moment it starts, nothing else unmaps the blob.
    private func unmap(_ id: UInt32, then: AfterUnmap) {
        resources[id]?.isMapped = false
        guard let memory = sharedMemory, let range = mapped?.range(of: id) else { return }
        hostOperations += 1
        memory.unmap(
            at: range.lowerBound, length: range.upperBound - range.lowerBound,
            done: whenHostAnswers(.unmapped(id, then: then)))
    }

    // The renderer's memory of the blob goes, once the guest no longer sees it.
    private func release(_ id: UInt32) {
        guard mapped?.remove(resource: id) != nil else { return }
        renderer.unmapBlob(id)
        counters.mappedBytes = Int(mapped?.bytes ?? 0)
    }

    private func whenHostAnswers(_ answer: HostAnswer) -> @Sendable ((any Error)?) -> Void {
        let (handle, schedule, epoch) = (handle, schedule, epoch)
        return { error in
            let failure = error.map { String(describing: $0) }
            schedule { handle.device?.hostAnswered(answer, failure: failure, epoch: epoch) }
        }
    }

    private func hostAnswered(_ answer: HostAnswer, failure: String?, epoch: Int) {
        guard epoch == self.epoch else { return }
        hostOperations -= 1
        if let failure {
            Self.logger.error(
                "The host-visible region refused \(answer.description, privacy: .public): \(failure, privacy: .public)"
            )
        }
        if isResetting {
            // A map from before the reset that the host made is unmapped too.
            if case .mapped(let id, _) = answer, failure == nil {
                unmap(id, then: .nothing)
            }
            if hostOperations == 0 {
                finishReset()
            }
            return
        }
        var type = GPUResponse.noData
        var cache: UInt32?
        switch answer {
        case .mapped(let id, let mode):
            if failure == nil {
                resources[id]?.isMapped = true
                cache = mode
            } else {
                release(id)
                type = GPUResponse.unspecified
            }
        case .unmapped(let id, let then):
            // The host refuses an unmap only of a machine that is gone, so the memory is no one's either way.
            release(id)
            if case .destroy = then {
                destroyResource(id)
            }
        }
        if let entry = awaiting {
            awaiting = nil
            if entry.reply == nil {
                let reply =
                    cache.map { GPUReply.mapInfo(for: entry.header, cache: $0) }
                    ?? GPUReply.header(type, for: entry.header)
                noteRefusal(entry.header.type, reply)
                entry.reply = reply
                // One without a fence waits for nothing else.
                if !entry.header.isFenced {
                    entry.deliver(reply)
                }
            }
            flush()
        }
        runHeld()
    }

    // MARK: - Failures

    private func refused(_ command: UInt32, _ type: UInt32) {
        counters.refused += 1
        Self.logger.debug(
            "GPU request \(String(format: "0x%04x", command), privacy: .public) refused with \(String(format: "0x%04x", type), privacy: .public)"
        )
    }

    // A host OpenGL error ends the guest context that caused it; the log keeps each context's first and a few more.
    private func rendererFailed(_ what: String, context: UInt32?) {
        counters.rendererErrors += 1
        let detail = renderer.lastError ?? "no detail"
        if let context, contexts[context] != nil {
            lose(context, because: "the renderer refused \(what): \(detail)")
            return
        }
        guard counters.rendererErrors <= Self.loggedFailures else { return }
        Self.logger.error("The renderer refused \(what, privacy: .public): \(detail, privacy: .public)")
    }

    private func lose(_ context: UInt32, because reason: String) {
        guard var entry = contexts[context], !entry.isLost else { return }
        entry.isLost = true
        contexts[context] = entry
        counters.lostContexts += 1
        Self.logger.error(
            "GPU context \(context, privacy: .public) (\(entry.name, privacy: .public)) draws no more, as \(reason, privacy: .public)"
        )
    }

    // A guest's name, kept to printable ASCII.
    static func printable(_ name: Data) -> String {
        let bytes = name.prefix(GPUProtocol.largestContextName).map { (0x20..<0x7F).contains($0) ? $0 : 0x3F }
        return String(decoding: bytes, as: UTF8.self)
    }

    // MARK: - Sizes

    // Before the renderer allocates: every texel of the largest format; nil for a shape no renderer takes.
    static func largestBytes(of description: GPUResourceDescription) -> Int? {
        let d = description
        guard d.target <= 8, d.lastLevel <= GPULimits.largestLevel, d.samples <= GPULimits.largestSamples else {
            return nil
        }
        guard d.target != 0 else {
            return d.width >= 1 && d.height == 1 && d.depth == 1 && d.arraySize == 1 ? Int(d.width) : nil
        }
        guard (1...GPULimits.largestSide).contains(d.width), (1...GPULimits.largestSide).contains(d.height),
            (1...GPULimits.largestDepth).contains(d.depth), (1...GPULimits.largestDepth).contains(d.arraySize)
        else { return nil }
        return bytes(of: d) { width in width * GPULimits.largestTexel }
    }

    // The renderer's row of the first level, which no level's row is longer than, for every texel row of every level:
    // a block-compressed format's row of blocks counts once for each texel row it covers.
    static func bytes(of description: GPUResourceDescription, rowBytes: Int) -> Int? {
        guard rowBytes > 0 else { return nil }
        guard description.target != 0 else { return rowBytes }
        return bytes(of: description) { _ in rowBytes }
    }

    // Each level by its own sides, layers and samples fixed; nil past Int.
    private static func bytes(of d: GPUResourceDescription, row: (_ width: Int) -> Int) -> Int? {
        // vrend gives a cube its six faces whatever the array size says.
        let layers = d.target == 4 ? max(Int(d.arraySize), 6) : Int(d.arraySize)
        var total = 0
        for level in 0...Int(d.lastLevel) {
            let depth = d.target == 3 ? max(1, Int(d.depth) >> level) : Int(d.depth)
            var bytes = row(max(1, Int(d.width) >> level))
            for factor in [max(1, Int(d.height) >> level), depth, layers, max(Int(d.samples), 1)] {
                let (product, overflow) = bytes.multipliedReportingOverflow(by: factor)
                guard !overflow else { return nil }
                bytes = product
            }
            let (sum, overflow) = total.addingReportingOverflow(bytes)
            guard !overflow else { return nil }
            total = sum
        }
        return total
    }

    // Gallium targets: 0 buffer, 1 1D, 2 2D, 3 3D, 4 cube, 5 rect, 6 1D array, 7 2D array, 8 cube array.
    static func box(_ box: GPUBox, level: UInt32, fits d: GPUResourceDescription) -> Bool {
        guard level <= d.lastLevel, level < 32 else { return false }
        let width = max(1, d.width >> level)
        let height = max(1, d.height >> level)
        let depth = max(1, d.depth >> level)
        func within(_ start: UInt32, _ size: UInt32, _ limit: UInt32) -> Bool {
            UInt64(start) + UInt64(size) <= UInt64(limit)
        }
        let plane = within(box.x, box.width, width) && within(box.y, box.height, height)
        switch d.target {
        case 0, 1: return within(box.x, box.width, width) && within(box.y, box.height, 1) && within(box.z, box.depth, 1)
        case 6:
            return within(box.x, box.width, width) && within(box.y, box.height, d.arraySize)
                && within(box.z, box.depth, 1)
        case 2, 5: return plane && within(box.z, box.depth, 1)
        case 3: return plane && within(box.z, box.depth, depth)
        case 4: return plane && within(box.z, box.depth, 6)
        case 7, 8: return plane && within(box.z, box.depth, d.arraySize)
        default: return false
        }
    }
}

extension GPUCommand {
    var needsVirgl: Bool {
        switch self {
        case .getCapsetInfo, .getCapset, .contextCreate, .contextDestroy, .contextAttachResource,
            .contextDetachResource, .resourceCreate3D, .transferToHost3D, .transferFromHost3D, .submit3D:
            true
        default: false
        }
    }

    var needsBlob: Bool {
        switch self {
        case .resourceCreateBlob, .setScanoutBlob, .resourceMapBlob, .resourceUnmapBlob: true
        default: false
        }
    }
}
