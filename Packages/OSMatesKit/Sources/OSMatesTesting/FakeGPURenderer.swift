import Darwin
import Foundation
import Metal
import OSMatesGPU
import Synchronization

// Records what a device asks and what a real renderer would not survive; fences signal as a test says.
public final class FakeGPURenderer: GPURenderer, @unchecked Sendable {
    // The calls a test makes fail.
    public enum Call: Hashable, Sendable {
        case resource
        case backing
        case context
        case transfer
        case submit
        case fence
        case blob
        case map
        case present
        case read
        case copy
    }

    // A scanout's copy of a blob, as the display would draw it.
    public struct Copy: Equatable, Sendable {
        public var width: Int
        public var height: Int
        public var order: GPUPixelOrder
        public var pixels: [UInt8]
    }

    // A blob's host memory a scanout shows in place, as the renderer would read it without a copy.
    public struct Shown: Equatable, Sendable {
        public var blob: UInt32
        public var offset: Int
        public var rowBytes: Int
        public var width: Int
        public var height: Int
        public var order: GPUPixelOrder

        public init(blob: UInt32, offset: Int, rowBytes: Int, width: Int, height: Int, order: GPUPixelOrder) {
            (self.blob, self.offset, self.rowBytes, self.width, self.height, self.order) =
                (blob, offset, rowBytes, width, height, order)
        }
    }

    public struct State: Sendable {
        public var resources: [UInt32: GPUResourceDescription] = [:]
        // The lengths of each backing's vectors.
        public var backings: [UInt32: [Int]] = [:]
        public var contexts: [UInt32: Data] = [:]
        // Each context's capability set, 0 for the default.
        public var contextCapsets: [UInt32: UInt32] = [:]
        // Each blob, the context that made it and that context's capability set then.
        public var blobs: [UInt32: (blob: GPUBlob, context: UInt32, capset: UInt32)] = [:]
        // The blobs whose host memory the device holds mapped, and their lengths.
        public var maps: [UInt32: Int] = [:]
        // What a map's memory says of its caching, and how far off the Mac's pages it starts.
        public var mapCache: UInt32 = 1
        public var mapMisalignment = 0
        public var attachments: Set<[UInt32]> = []
        public var transfers: [(transfer: GPUTransfer, context: UInt32, toHost: Bool)] = []
        public var submitted: [(context: UInt32, commands: Data)] = []
        // Fences made and not yet signalled, in the order they were made.
        public var fences: [UInt32] = []
        public var contextFences: [(context: UInt32, ring: UInt8, fence: UInt64)] = []
        public var polls = 0
        public var resets = 0
        public var violations: [String] = []
        public var failing: Set<Call> = []
        // VIRGL and VIRGL2 as virglrenderer 1.x has them.
        public var capsets: [UInt32: (version: UInt32, size: Int)] = [1: (1, 308), 2: (2, 1408)]
        public var bytesPerTexel = 4
        // Makes `poll` signal every fence, and every context's fences on their rings.
        public var signalsOnPoll = false
        public var signalsRingsOnPoll = false
        // What the display showed: each present's frame and texture size, each read's frame and size.
        public var presents: [(frame: GPUFrame, width: Int, height: Int)] = []
        public var reads: [(frame: GPUFrame, width: Int, height: Int)] = []
        // The B8G8R8A8 pixel every read gives.
        public var pixel: [UInt8] = [0x40, 0x80, 0xC0, 0xFF]
        // Leaves a present's event unsignalled, as a GPU that lost the work would.
        public var holdsEvents = false
        // Each scanout's copy, and how many copies were made.
        public var copies: [Int: Copy] = [:]
        public var copiesMade = 0
        // Blobs whose host memory the display may read, as shared memory the renderer exports.
        public var displayable: Set<UInt32> = []
        // Whether the displayable blobs' memory reads in place, as Metal reads exported shared memory.
        public var showsInPlace = false
        // Each scanout's blob shown in place, and how many times one was set up.
        public var shown: [Int: Shown] = [:]
        public var showsMade = 0
    }

    // `state` is guarded by itself; `vectors` and `fenceSignaled` are used on the device's thread alone.
    private let state = Mutex(State())
    private var vectors: [UInt32: (UnsafeMutablePointer<iovec>, Int)] = [:]
    private var memory: [UInt32: UnsafeMutableRawPointer] = [:]
    // Host memory of blobs the display reads, filled with `fillDisplayBytes`.
    private var displayMemory: [UInt32: UnsafeMutableRawBufferPointer] = [:]
    public var fenceSignaled: ((UInt32) -> Void)?
    public var contextFenceSignaled: ((_ context: UInt32, _ ring: UInt8, _ fence: UInt64) -> Void)?
    // The region whose mappings the fake checks: no blob's memory goes while the guest still sees it.
    public weak var region: FakeGPUSharedMemory?
    public var lastError: String? { "the fake renderer refused" }

    public let metalDevice: (any MTLDevice)? = MTLCreateSystemDefaultDevice()

    public init() {}

    deinit {
        for bytes in memory.values {
            bytes.deallocate()
        }
        for bytes in displayMemory.values {
            bytes.deallocate()
        }
    }

    public var current: State { state.withLock { $0 } }

    public func update(_ change: (inout State) -> Void) {
        state.withLock { change(&$0) }
    }

    private func fails(_ call: Call) -> Bool {
        state.withLock { $0.failing.contains(call) }
    }

    private func violation(_ text: String) {
        state.withLock { $0.violations.append(text) }
    }

    // Signals `fence`, which means every fence made before it too, as virglrenderer's fences do.
    public func signal(_ fence: UInt32) {
        state.withLock { state in
            guard let index = state.fences.firstIndex(of: fence) else { return }
            state.fences.removeFirst(index + 1)
        }
        fenceSignaled?(fence)
    }

    // Signals `fence` on the context's ring, which means every fence made before it on that ring too.
    public func signal(_ fence: UInt64, context: UInt32, ring: UInt8) {
        state.withLock { state in
            state.contextFences.removeAll { $0.context == context && $0.ring == ring && $0.fence <= fence }
        }
        contextFenceSignaled?(context, ring, fence)
    }

    public var capsets: [UInt32] {
        state.withLock { $0.capsets.filter { $0.value.size > 0 }.keys.sorted() }
    }

    public func capset(_ id: UInt32) -> (version: UInt32, size: Int) {
        state.withLock { $0.capsets[id] ?? (0, 0) }
    }

    public func fillCapset(_ id: UInt32, version: UInt32, into buffer: UnsafeMutableRawBufferPointer) {
        for index in buffer.indices {
            buffer[index] = UInt8(truncatingIfNeeded: Int(id) &+ index)
        }
    }

    public func createResource(_ resource: GPUResourceDescription) -> Bool {
        guard !fails(.resource) else { return false }
        return state.withLock { state in
            guard state.resources[resource.resource] == nil, state.blobs[resource.resource] == nil else {
                state.violations.append("resource \(resource.resource) made twice")
                return false
            }
            state.resources[resource.resource] = resource
            return true
        }
    }

    public func rowBytes(ofResource id: UInt32) -> Int? {
        state.withLock { state in
            guard let resource = state.resources[id] else { return nil }
            return resource.target == 0 ? Int(resource.width) : Int(resource.width) * state.bytesPerTexel
        }
    }

    public func destroyResource(_ id: UInt32) {
        if vectors[id] != nil {
            violation("resource \(id) destroyed with its backing attached")
        }
        displayMemory.removeValue(forKey: id)?.deallocate()
        if memory[id] != nil {
            violation("blob \(id) destroyed while mapped")
        }
        state.withLock { state in
            state.resources[id] = nil
            state.blobs[id] = nil
            state.attachments = state.attachments.filter { $0[1] != id }
        }
    }

    public func attachBacking(_ vectors: UnsafeMutablePointer<iovec>, count: Int, toResource id: UInt32) -> Bool {
        guard !fails(.backing) else { return false }
        guard self.vectors[id] == nil else {
            violation("a second backing on resource \(id)")
            return false
        }
        guard current.resources[id] != nil || current.blobs[id] != nil else {
            violation("a backing on resource \(id), which does not exist")
            return false
        }
        self.vectors[id] = (vectors, count)
        let lengths = (0..<count).map { vectors[$0].iov_len }
        state.withLock { $0.backings[id] = lengths }
        return true
    }

    public func detachBacking(fromResource id: UInt32) {
        vectors[id] = nil
        state.withLock { $0.backings[id] = nil }
    }

    public func createContext(_ id: UInt32, name: Data, capset: UInt32) -> Bool {
        guard !fails(.context) else { return false }
        state.withLock { state in
            state.contexts[id] = name
            state.contextCapsets[id] = capset
        }
        return true
    }

    public func destroyContext(_ id: UInt32) {
        state.withLock { state in
            state.contexts[id] = nil
            state.contextCapsets[id] = nil
            state.contextFences.removeAll { $0.context == id }
            state.attachments = state.attachments.filter { $0[0] != id }
        }
    }

    public func attach(resource: UInt32, toContext context: UInt32) {
        state.withLock { _ = $0.attachments.insert([context, resource]) }
    }

    public func detach(resource: UInt32, fromContext context: UInt32) {
        state.withLock { _ = $0.attachments.remove([context, resource]) }
    }

    // Reads both ends of every vector of the resource's backing, as the renderer would read or write them.
    public func transfer(_ transfer: GPUTransfer, context: UInt32, toHost: Bool) -> Bool {
        guard let (pointer, count) = vectors[transfer.resource] else {
            violation("a transfer on resource \(transfer.resource) without a backing")
            return false
        }
        var sum = 0
        for index in 0..<count where pointer[index].iov_len > 0 {
            let bytes = pointer[index].iov_base.assumingMemoryBound(to: UInt8.self)
            sum &+= Int(bytes[0]) &+ Int(bytes[pointer[index].iov_len - 1])
        }
        _ = sum
        guard !fails(.transfer) else { return false }
        state.withLock { $0.transfers.append((transfer, context, toHost)) }
        return true
    }

    public func submit(_ commands: UnsafeRawBufferPointer, toContext id: UInt32) -> Bool {
        if Int(bitPattern: commands.baseAddress) % 4 != 0 {
            violation("a command stream not aligned to its words")
        }
        guard !fails(.submit) else { return false }
        state.withLock { $0.submitted.append((id, Data(commands))) }
        return true
    }

    public func createFence(_ id: UInt32) -> Bool {
        guard !fails(.fence) else { return false }
        state.withLock { $0.fences.append(id) }
        return true
    }

    public func createContextFence(_ fence: UInt64, context: UInt32, ring: UInt8) -> Bool {
        guard !fails(.fence) else { return false }
        return state.withLock { state in
            guard state.contexts[context] != nil else {
                state.violations.append("a fence on context \(context), which does not exist")
                return false
            }
            state.contextFences.append((context, ring, fence))
            return true
        }
    }

    // Keeps the vectors of a blob with guest memory, as virglrenderer does.
    public func createBlob(_ blob: GPUBlob, context: UInt32, vectors: UnsafeMutablePointer<iovec>?, count: Int)
        -> Bool
    {
        guard !fails(.blob) else { return false }
        let made = state.withLock { state in
            guard state.resources[blob.resource] == nil, state.blobs[blob.resource] == nil else {
                state.violations.append("resource \(blob.resource) made twice")
                return false
            }
            if blob.memory != 1, state.contexts[context] == nil {
                state.violations.append("blob \(blob.resource) of context \(context), which does not exist")
                return false
            }
            state.blobs[blob.resource] = (blob, context, state.contextCapsets[context] ?? 0)
            return true
        }
        guard made else { return false }
        if let vectors, count > 0 {
            self.vectors[blob.resource] = (vectors, count)
            let lengths = (0..<count).map { vectors[$0].iov_len }
            state.withLock { $0.backings[blob.resource] = lengths }
        }
        return true
    }

    // Page-aligned memory of the length asked for, or off its pages by `mapMisalignment`.
    public func mapBlob(_ id: UInt32, length: Int, capset: UInt32) -> GPUBlobMapping? {
        guard !fails(.map) else { return nil }
        guard memory[id] == nil, let made = current.blobs[id] else {
            violation("blob \(id) mapped twice or unknown")
            return nil
        }
        if made.capset != capset {
            violation("blob \(id) of capset \(made.capset) mapped as one of \(capset)")
        }
        let (cache, misalignment) = state.withLock { ($0.mapCache, $0.mapMisalignment) }
        let bytes = UnsafeMutableRawPointer.allocate(byteCount: length + misalignment, alignment: 16384)
        memory[id] = bytes
        state.withLock { $0.maps[id] = length }
        return GPUBlobMapping(bytes: bytes + misalignment, length: length, cache: cache)
    }

    public func unmapBlob(_ id: UInt32) {
        guard let bytes = memory.removeValue(forKey: id) else {
            violation("blob \(id) unmapped and not mapped")
            return
        }
        if let region, region.sees(bytes, length: current.maps[id] ?? 0) {
            violation("blob \(id)'s memory went while the guest still saw it")
        }
        bytes.deallocate()
        state.withLock { $0.maps[id] = nil }
    }

    // The guest's map when there is one, else memory of the fake's own, for a blob of a host's memory the test allows.
    public func displayBytes(ofBlob id: UInt32, length: Int) -> UnsafeRawPointer? {
        if let mapped = memory[id], (current.maps[id] ?? 0) >= length { return UnsafeRawPointer(mapped) }
        guard current.displayable.contains(id), current.blobs[id] != nil, length > 0 else { return nil }
        if let bytes = displayMemory[id] {
            return bytes.count >= length ? UnsafeRawPointer(bytes.baseAddress) : nil
        }
        let bytes = UnsafeMutableRawBufferPointer.allocate(byteCount: length, alignment: 16384)
        bytes.initializeMemory(as: UInt8.self, repeating: 0)
        displayMemory[id] = bytes
        return UnsafeRawPointer(bytes.baseAddress)
    }

    // On the device's thread: writes `pixels` from `offset` of a blob's host memory, as the host's GPU would draw.
    public func fillDisplayBytes(ofBlob id: UInt32, at offset: Int, with pixels: [UInt8]) {
        if let mapped = memory[id] {
            (mapped + offset).copyMemory(from: pixels, byteCount: pixels.count)
        } else if let bytes = displayMemory[id], let base = bytes.baseAddress, offset + pixels.count <= bytes.count {
            (base + offset).copyMemory(from: pixels, byteCount: pixels.count)
        }
    }

    public func copy(
        _ pixels: UnsafeRawBufferPointer, toScanout index: Int, width: Int, height: Int, order: GPUPixelOrder
    ) -> Bool {
        guard !fails(.copy) else { return false }
        guard pixels.count >= width * height * 4 else {
            violation("a copy of \(pixels.count) bytes for \(width) x \(height)")
            return false
        }
        let copy = Copy(width: width, height: height, order: order, pixels: Array(pixels.prefix(width * height * 4)))
        state.withLock { state in
            state.copies[index] = copy
            state.shown[index] = nil
            state.copiesMade += 1
        }
        return true
    }

    public func show(
        blob id: UInt32, length: Int, offset: Int, rowBytes: Int, width: Int, height: Int, order: GPUPixelOrder,
        onScanout index: Int
    ) -> Bool {
        state.withLock { state in
            guard state.showsInPlace, state.displayable.contains(id), state.blobs[id] != nil else { return false }
            guard offset + (height - 1) * rowBytes + width * 4 <= length else {
                state.violations.append("blob \(id) shown past its \(length) bytes")
                return false
            }
            state.shown[index] = Shown(
                blob: id, offset: offset, rowBytes: rowBytes, width: width, height: height, order: order)
            state.copies[index] = nil
            state.showsMade += 1
            return true
        }
    }

    public func dropCopy(ofScanout index: Int) {
        state.withLock { state in
            state.copies[index] = nil
            state.shown[index] = nil
        }
    }

    public func poll() {
        let (fences, rings) = state.withLock { state in
            state.polls += 1
            return (state.signalsOnPoll ? state.fences : [], state.signalsRingsOnPoll ? state.contextFences : [])
        }
        if let last = fences.last {
            signal(last)
        }
        for entry in rings {
            signal(entry.fence, context: entry.context, ring: entry.ring)
        }
    }

    // Signals the event at once, as the GPU would once it drew.
    public func present(
        _ frame: GPUFrame, into texture: any MTLTexture, signal event: any MTLSharedEvent, value: UInt64
    )
        -> Bool
    {
        guard !fails(.present) else { return false }
        let holds = state.withLock { state in
            state.presents.append((frame, texture.width, texture.height))
            return state.holdsEvents
        }
        if !holds {
            event.signaledValue = value
        }
        return true
    }

    public func read(_ frame: GPUFrame, width: Int, height: Int, into buffer: UnsafeMutableRawBufferPointer) -> Bool {
        guard !fails(.read) else { return false }
        let pixel = state.withLock { state in
            state.reads.append((frame, width, height))
            return state.pixel
        }
        for offset in stride(from: 0, to: min(buffer.count, width * height * 4), by: 4) {
            for byte in 0..<4 {
                buffer[offset + byte] = pixel[byte]
            }
        }
        return true
    }

    public func reset() {
        if !vectors.isEmpty {
            violation("a reset with backing attached to \(vectors.keys.sorted())")
        }
        if !memory.isEmpty {
            violation("a reset with blobs mapped: \(memory.keys.sorted())")
        }
        vectors.removeAll()
        state.withLock { state in
            state.resources.removeAll()
            state.blobs.removeAll()
            state.backings.removeAll()
            state.contexts.removeAll()
            state.contextCapsets.removeAll()
            state.attachments.removeAll()
            state.fences.removeAll()
            state.contextFences.removeAll()
            state.copies.removeAll()
            state.shown.removeAll()
            state.resets += 1
        }
        for bytes in displayMemory.values {
            bytes.deallocate()
        }
        displayMemory.removeAll()
    }
}
