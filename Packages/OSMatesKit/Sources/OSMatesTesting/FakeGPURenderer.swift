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
        case present
        case read
    }

    public struct State: Sendable {
        public var resources: [UInt32: GPUResourceDescription] = [:]
        // The lengths of each backing's vectors.
        public var backings: [UInt32: [Int]] = [:]
        public var contexts: [UInt32: Data] = [:]
        public var attachments: Set<[UInt32]> = []
        public var transfers: [(transfer: GPUTransfer, context: UInt32, toHost: Bool)] = []
        public var submitted: [(context: UInt32, commands: Data)] = []
        // Fences made and not yet signalled, in the order they were made.
        public var fences: [UInt32] = []
        public var polls = 0
        public var resets = 0
        public var violations: [String] = []
        public var failing: Set<Call> = []
        // VIRGL and VIRGL2 as virglrenderer 1.x has them.
        public var capsets: [UInt32: (version: UInt32, size: Int)] = [1: (1, 308), 2: (2, 1408)]
        public var bytesPerTexel = 4
        // Makes `poll` signal every fence.
        public var signalsOnPoll = false
        // What the display showed: each present's frame and texture size, each read's frame and size.
        public var presents: [(frame: GPUFrame, width: Int, height: Int)] = []
        public var reads: [(frame: GPUFrame, width: Int, height: Int)] = []
        // The B8G8R8A8 pixel every read gives.
        public var pixel: [UInt8] = [0x40, 0x80, 0xC0, 0xFF]
        // Leaves a present's event unsignalled, as a GPU that lost the work would.
        public var holdsEvents = false
    }

    // `state` is guarded by itself; `vectors` and `fenceSignaled` are used on the device's thread alone.
    private let state = Mutex(State())
    private var vectors: [UInt32: (UnsafeMutablePointer<iovec>, Int)] = [:]
    public var fenceSignaled: ((UInt32) -> Void)?
    public var lastError: String? { "the fake renderer refused" }

    public let metalDevice: (any MTLDevice)? = MTLCreateSystemDefaultDevice()

    public init() {}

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
            guard state.resources[resource.resource] == nil else {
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
        state.withLock { state in
            state.resources[id] = nil
            state.attachments = state.attachments.filter { $0[1] != id }
        }
    }

    public func attachBacking(_ vectors: UnsafeMutablePointer<iovec>, count: Int, toResource id: UInt32) -> Bool {
        guard !fails(.backing) else { return false }
        guard self.vectors[id] == nil else {
            violation("a second backing on resource \(id)")
            return false
        }
        guard current.resources[id] != nil else {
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

    public func createContext(_ id: UInt32, name: Data) -> Bool {
        guard !fails(.context) else { return false }
        state.withLock { $0.contexts[id] = name }
        return true
    }

    public func destroyContext(_ id: UInt32) {
        state.withLock { state in
            state.contexts[id] = nil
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

    public func poll() {
        let fences = state.withLock { state -> [UInt32] in
            state.polls += 1
            return state.signalsOnPoll ? state.fences : []
        }
        if let last = fences.last {
            signal(last)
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
        vectors.removeAll()
        state.withLock { state in
            state.resources.removeAll()
            state.backings.removeAll()
            state.contexts.removeAll()
            state.attachments.removeAll()
            state.fences.removeAll()
            state.resets += 1
        }
    }
}
