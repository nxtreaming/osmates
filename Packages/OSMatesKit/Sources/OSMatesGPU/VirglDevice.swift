import Darwin
import Foundation
import Metal
import os

public enum GPUQueue: Int, Sendable {
    case control = 0
    case cursor = 1
}

// The scanout's resource and the rectangle of it the guest shows.
public struct GPUScanout: Equatable, Sendable {
    public var resource: UInt32
    public var rectangle: GPURectangle

    public init(resource: UInt32, rectangle: GPURectangle) {
        self.resource = resource
        self.rectangle = rectangle
    }
}

// A virtio GPU with the virgl capability sets (VIRTIO 1.3, 5.7); only the renderer's thread calls it, so nothing locks.
final class VirglDevice {
    private struct Resource {
        var description: GPUResourceDescription
        // What it counts against `GPULimits.resourceBytes`.
        var bytes: Int
        var backing: Backing?
    }

    // The vectors the renderer holds for a resource, and the regions that keep their memory mapped.
    private final class Backing {
        let vectors: UnsafeMutablePointer<iovec>
        let regions: [GPUMemoryRegion]

        init(_ regions: [GPUMemoryRegion]) {
            self.regions = regions
            vectors = UnsafeMutablePointer<iovec>.allocate(capacity: regions.count)
            for (index, region) in regions.enumerated() {
                vectors[index] = iovec(iov_base: region.bytes, iov_len: region.length)
            }
        }

        deinit {
            vectors.deallocate()
        }
    }

    private struct Context {
        var name: String
        var isLost = false
        let holdings = VirglHoldings()
    }

    // A reply without a fence still waits for the fenced ones before it.
    private struct Pending {
        var fence: UInt32?
        var reply: Data
        var deliver: @Sendable (Data) -> Void
    }

    static let logger = Logger(subsystem: "com.osmates.OSMates", category: "gpu")
    // Renderer failures logged in full; the counter keeps the rest.
    static let loggedFailures = 32
    // The virtio GPU 2D formats (5.7.6.8), which are virgl's numbers too.
    static let formats2D: Set<UInt32> = [1, 2, 3, 4, 67, 68, 121, 134]

    let renderer: any GPURenderer
    let limits: GPULimits
    private(set) var width: Int
    private(set) var height: Int
    private(set) var edid: [UInt8]?
    // A display the guest's driver has not read since it changed.
    private var displayUnread = false
    var displayRead: (() -> Void)?
    // A flushed frame, another scanout, or the cursor's new shape or place.
    var frameChanged: (() -> Void)?
    // Whether the driver took VIRTIO_GPU_F_VIRGL; without it only the 2D commands are the guest's.
    var acceptsVirgl = true
    private var resources: [UInt32: Resource] = [:]
    private var contexts: [UInt32: Context] = [:]
    private(set) var scanout: GPUScanout?
    private(set) var cursor: GPUCursor?
    private var pending: [Pending] = []
    // The renderer's last fence id; a test starts it near the wrap.
    var lastFence: UInt32 = 0
    private var stream: UnsafeMutableRawBufferPointer?
    private(set) var counters = GPUCounters()

    init(renderer: any GPURenderer, width: Int, height: Int, edid: [UInt8]?, limits: GPULimits = .standard) {
        self.renderer = renderer
        self.width = width
        self.height = height
        self.edid = edid
        self.limits = limits
        renderer.fenceSignaled = { [unowned self] fence in fenceSignaled(fence) }
    }

    deinit {
        renderer.fenceSignaled = nil
        stream?.deallocate()
    }

    var isWaitingForFences: Bool { !pending.isEmpty }

    // The size GET_DISPLAY_INFO tells from now on, and its EDID; the guest's driver reads them after a display event.
    func setDisplay(width: Int, height: Int, edid: [UInt8]?) {
        self.width = width
        self.height = height
        self.edid = edid
        displayUnread = true
    }

    // The cursor shows only on a scanout.
    var frame: GPUFrame {
        guard let scanout else { return GPUFrame() }
        let shape = cursor.flatMap { cursor in
            resources[cursor.resource].map {
                GPUFrame.Cursor(
                    resource: cursor.resource, x: cursor.x, y: cursor.y, width: $0.description.width,
                    height: $0.description.height)
            }
        }
        return GPUFrame(scanout: scanout, cursor: shape)
    }

    func present(into texture: any MTLTexture, signal event: any MTLSharedEvent, value: UInt64) -> Bool {
        guard renderer.present(frame, into: texture, signal: event, value: value) else {
            rendererFailed("a present of the display", context: nil)
            return false
        }
        return true
    }

    // Black without a scanout; nil when the renderer failed.
    func read(width: Int, height: Int) -> GPUPixels? {
        guard (1...Int(GPULimits.largestSide)).contains(width), (1...Int(GPULimits.largestSide)).contains(height)
        else { return nil }
        var bytes = Data(count: width * height * 4)
        let frame = frame
        guard frame.scanout != nil else { return GPUPixels(bytes: bytes, width: width, height: height) }
        let read = bytes.withUnsafeMutableBytes { renderer.read(frame, width: width, height: height, into: $0) }
        guard read else {
            rendererFailed("a read of the display", context: nil)
            return nil
        }
        return GPUPixels(bytes: bytes, width: width, height: height)
    }

    // Replies go to `deliver` in the guest's order of fenced requests; a request without a fence is answered at once.
    func execute(
        _ request: GPURequest, on queue: GPUQueue, backing: [GPUMemoryRegion]? = nil,
        deliver: @escaping @Sendable (Data) -> Void
    ) {
        counters.requests += 1
        let reply = handle(request, on: queue, backing: backing)
        let type = GPURequest.Header(reply).type
        if type >= GPUResponse.unspecified {
            refused(request.header.type, type)
        }
        respond(to: request.header, with: reply, deliver: deliver)
    }

    // A request the transport could not decode, which still keeps its place among the fenced ones.
    func refuse(_ header: GPURequest.Header, with type: UInt32, deliver: @escaping @Sendable (Data) -> Void) {
        counters.requests += 1
        refused(header.type, type)
        respond(to: header, with: GPUReply.header(type, for: header), deliver: deliver)
    }

    private func respond(to header: GPURequest.Header, with reply: Data, deliver: @escaping @Sendable (Data) -> Void) {
        guard header.isFenced else {
            deliver(reply)
            return
        }
        lastFence = lastFence == UInt32.max ? 1 : lastFence + 1
        if renderer.createFence(lastFence) {
            counters.fencesCreated += 1
            pending.append(Pending(fence: lastFence, reply: reply, deliver: deliver))
        } else {
            // Its work may still run: the reply does not claim the fence, and goes after those before it.
            rendererFailed("a fence", context: nil)
            var header = header
            header.flags &= ~GPUProtocol.fenceFlag
            let reply = GPUReply.header(GPUResponse.unspecified, for: header)
            pending.append(Pending(fence: nil, reply: reply, deliver: deliver))
        }
        counters.pendingFences = pending.count
        completeFences(upTo: nil)
    }

    func poll() {
        renderer.poll()
    }

    // Each fence signalled covers those before it; ids wrap, so an earlier one is less than 2^31 behind.
    private func fenceSignaled(_ fence: UInt32) {
        completeFences(upTo: fence)
    }

    private func completeFences(upTo signaled: UInt32?) {
        var done = 0
        for entry in pending {
            if let fence = entry.fence {
                guard let signaled, Int32(bitPattern: fence &- signaled) <= 0 else { break }
                counters.fencesCompleted += 1
            }
            done += 1
        }
        guard done > 0 else { return }
        let finished = pending.prefix(done)
        pending.removeFirst(done)
        counters.pendingFences = pending.count
        for entry in finished {
            entry.deliver(entry.reply)
        }
    }

    // Drops the replies still waiting, as the queues they came from are gone, and everything the renderer holds.
    func reset() {
        pending.removeAll()
        for (id, resource) in resources where resource.backing != nil {
            renderer.detachBacking(fromResource: id)
        }
        renderer.reset()
        resources.removeAll()
        contexts.removeAll()
        scanout = nil
        cursor = nil
        frameChanged?()
        counters.pendingFences = 0
        counters.resources = 0
        counters.resourceBytes = 0
        counters.contexts = 0
        counters.backingEntries = 0
        counters.holdings = VirglHoldings.Totals()
        counters.resets += 1
    }

    // MARK: - Commands

    private func handle(_ request: GPURequest, on queue: GPUQueue, backing: [GPUMemoryRegion]?) -> Data {
        let header = request.header
        func reply(_ type: UInt32) -> Data { GPUReply.header(type, for: header) }
        switch (queue, request.command) {
        case (.cursor, .updateCursor(let cursor)), (.cursor, .moveCursor(let cursor)):
            let isUpdate = if case .updateCursor = request.command { true } else { false }
            return reply(setCursor(cursor, shape: isUpdate))
        case (.cursor, _), (.control, .updateCursor), (.control, .moveCursor):
            return reply(GPUResponse.unspecified)
        case (.control, let command):
            if !acceptsVirgl, command.needsVirgl {
                return reply(GPUResponse.unspecified)
            }
            return control(command, header: header, backing: backing)
        }
    }

    private func control(_ command: GPUCommand, header: GPURequest.Header, backing: [GPUMemoryRegion]?) -> Data {
        func reply(_ type: UInt32) -> Data { GPUReply.header(type, for: header) }
        switch command {
        case .getDisplayInfo:
            if displayUnread {
                displayUnread = false
                displayRead?()
            }
            return GPUReply.displayInfo(for: header, width: width, height: height)
        case .getEDID(let scanout):
            guard scanout == 0 else { return reply(GPUResponse.invalidScanout) }
            guard let edid else { return reply(GPUResponse.unspecified) }
            return GPUReply.edid(for: header, edid)
        case .getCapsetInfo(let index):
            guard index < GPUProtocol.capsets.count else { return reply(GPUResponse.invalidParameter) }
            let id = GPUProtocol.capsets[Int(index)]
            let capset = renderer.capset(id)
            return GPUReply.capsetInfo(
                for: header, id: id, version: capset.version, size: UInt32(clamping: capset.size))
        case .getCapset(let id, let version):
            guard GPUProtocol.capsets.contains(id) else { return reply(GPUResponse.invalidParameter) }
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
        case .resourceUnref(let id):
            guard resources[id] != nil else { return reply(GPUResponse.invalidResource) }
            destroyResource(id)
            return reply(GPUResponse.noData)
        case .attachBacking(let id, _):
            return reply(attachBacking(backing, to: id))
        case .detachBacking(let id):
            guard resources[id] != nil else { return reply(GPUResponse.invalidResource) }
            detachBacking(id)
            return reply(GPUResponse.noData)
        case .setScanout(let rectangle, let scanoutID, let id):
            guard scanoutID == 0 else { return reply(GPUResponse.invalidScanout) }
            guard id != 0 else {
                scanout = nil
                frameChanged?()
                return reply(GPUResponse.noData)
            }
            guard let resource = resources[id] else { return reply(GPUResponse.invalidResource) }
            guard Self.isShown(resource.description),
                rectangle.fits(width: resource.description.width, height: resource.description.height)
            else {
                return reply(GPUResponse.invalidParameter)
            }
            scanout = GPUScanout(resource: id, rectangle: rectangle)
            frameChanged?()
            return reply(GPUResponse.noData)
        case .resourceFlush(_, let id):
            guard resources[id] != nil else { return reply(GPUResponse.invalidResource) }
            if scanout?.resource == id {
                counters.flushes += 1
                frameChanged?()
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
            // VIRTIO_GPU_F_CONTEXT_INIT is not offered, so a capability set here is the guest's mistake.
            guard contextInit == 0 else { return reply(GPUResponse.invalidParameter) }
            guard contexts.count < limits.contexts, counters.subContexts < limits.subContexts else {
                return reply(GPUResponse.outOfMemory)
            }
            guard renderer.createContext(id, name: name) else {
                rendererFailed("a context", context: nil)
                return reply(GPUResponse.unspecified)
            }
            let context = Context(name: Self.printable(name))
            contexts[id] = context
            counters.contexts = contexts.count
            counters.holdings = counters.holdings + context.holdings.totals
            return reply(GPUResponse.noData)
        case .contextDestroy:
            guard let context = contexts.removeValue(forKey: header.context) else {
                return reply(GPUResponse.invalidContext)
            }
            renderer.destroyContext(header.context)
            counters.contexts = contexts.count
            counters.holdings = counters.holdings - context.holdings.totals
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
            return reply(submit(commands, to: header.context, holdings: context.holdings))
        case .updateCursor, .moveCursor:
            return reply(GPUResponse.unspecified)
        }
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

    private func destroyResource(_ id: UInt32) {
        detachBacking(id)
        renderer.destroyResource(id)
        if let resource = resources.removeValue(forKey: id) {
            counters.resourceBytes -= resource.bytes
        }
        counters.resources = resources.count
        if scanout?.resource == id || cursor?.resource == id {
            frameChanged?()
        }
        if scanout?.resource == id {
            scanout = nil
        }
        if cursor?.resource == id {
            cursor = nil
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

    // The stream is walked and run from one aligned copy, as the renderer reads it in words.
    private func submit(_ commands: Data, to context: UInt32, holdings: VirglHoldings) -> UInt32 {
        if (stream?.count ?? 0) < commands.count {
            stream?.deallocate()
            stream = UnsafeMutableRawBufferPointer.allocate(byteCount: commands.count, alignment: 16)
        }
        guard let stream else { return GPUResponse.unspecified }
        commands.withUnsafeBytes { stream.copyMemory(from: $0) }
        let words = UnsafeRawBufferPointer(rebasing: stream[0..<commands.count])
        let before = holdings.totals
        switch holdings.take(words, others: counters.holdings - before, limits: limits) {
        case .failure(let refusal):
            lose(context, because: "the device refused its commands, \(refusal)")
            return refusal == .shaderTooLong ? GPUResponse.invalidParameter : GPUResponse.outOfMemory
        case .success(let ceiling):
            let ran = renderer.submit(words, toContext: context)
            if !ran {
                holdings.freeze(at: ceiling)
            }
            counters.holdings = counters.holdings + (holdings.totals - before)
            guard ran else {
                rendererFailed("commands", context: context)
                return GPUResponse.invalidParameter
            }
            return GPUResponse.noData
        }
    }

    private func setCursor(_ cursor: GPUCursor, shape: Bool) -> UInt32 {
        guard cursor.scanout == 0 else { return GPUResponse.invalidScanout }
        guard shape else {
            guard self.cursor != nil else { return GPUResponse.noData }
            self.cursor?.x = cursor.x
            self.cursor?.y = cursor.y
            frameChanged?()
            return GPUResponse.noData
        }
        guard cursor.resource != 0 else {
            self.cursor = nil
            frameChanged?()
            return GPUResponse.noData
        }
        guard let resource = resources[cursor.resource] else { return GPUResponse.invalidResource }
        guard Self.isShown(resource.description) else { return GPUResponse.invalidParameter }
        self.cursor = cursor
        frameChanged?()
        return GPUResponse.noData
    }

    // What the display draws from: a 2D texture of one layer and one sample, which a scanout and a cursor are.
    static func isShown(_ description: GPUResourceDescription) -> Bool {
        description.target == 2 && description.arraySize == 1 && description.samples <= 1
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
        return bytes(of: d, block: TexelBlock(), blockBytes: GPULimits.largestTexel)
    }

    // The renderer's first row gives the format's block bytes; nil for a format of unknown layout.
    static func bytes(of description: GPUResourceDescription, rowBytes: Int) -> Int? {
        guard description.target != 0 else { return rowBytes }
        guard let block = TexelBlock(format: description.format) else { return nil }
        let across = block.across(Int(description.width))
        guard rowBytes > 0, rowBytes % across == 0 else { return nil }
        return bytes(of: description, block: block, blockBytes: rowBytes / across)
    }

    // Each level in whole blocks, sides halving and layers and samples fixed; nil past Int.
    static func bytes(of d: GPUResourceDescription, block: TexelBlock, blockBytes: Int) -> Int? {
        // vrend gives a cube its six faces whatever the array size says.
        let layers = d.target == 4 ? max(Int(d.arraySize), 6) : Int(d.arraySize)
        var total = 0
        for level in 0...Int(d.lastLevel) {
            let depth = d.target == 3 ? max(1, Int(d.depth) >> level) : Int(d.depth)
            let factors = [
                block.across(max(1, Int(d.width) >> level)), block.down(max(1, Int(d.height) >> level)),
                block.deep(depth), layers, max(Int(d.samples), 1),
            ]
            var bytes = blockBytes
            for factor in factors {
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
}
