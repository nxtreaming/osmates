import Darwin
import Foundation
import Metal

// virglrenderer in the worker; the device's renderer thread makes every call, and `poll` signals fences on it.
public protocol GPURenderer: AnyObject {
    // The renderer's 32-bit fence ids, each signalled once its work and all before it are done.
    var fenceSignaled: ((UInt32) -> Void)? { get set }
    // A context's ring and the guest's fence on it, signalled once its work and all before it on that ring are done.
    var contextFenceSignaled: ((_ context: UInt32, _ ring: UInt8, _ fence: UInt64) -> Void)? { get set }
    // What the renderer said of its last failure, for the log.
    var lastError: String? { get }

    // The capability sets it fills, in the order the device offers them.
    var capsets: [UInt32] { get }
    func capset(_ id: UInt32) -> (version: UInt32, size: Int)
    func fillCapset(_ id: UInt32, version: UInt32, into buffer: UnsafeMutableRawBufferPointer)
    func createResource(_ resource: GPUResourceDescription) -> Bool
    // Bytes of a row of the resource's first level, which bounds what it holds; nil when the renderer cannot say.
    func rowBytes(ofResource id: UInt32) -> Int?
    func destroyResource(_ id: UInt32)
    // The renderer keeps the vectors until `detachBacking`.
    func attachBacking(_ vectors: UnsafeMutablePointer<iovec>, count: Int, toResource id: UInt32) -> Bool
    func detachBacking(fromResource id: UInt32)
    // Capset 0 is the renderer's default, VIRGL2.
    func createContext(_ id: UInt32, name: Data, capset: UInt32) -> Bool
    func destroyContext(_ id: UInt32)
    func attach(resource: UInt32, toContext context: UInt32)
    func detach(resource: UInt32, fromContext context: UInt32)
    // Context 0 for the 2D transfers.
    func transfer(_ transfer: GPUTransfer, context: UInt32, toHost: Bool) -> Bool
    func submit(_ commands: UnsafeRawBufferPointer, toContext id: UInt32) -> Bool
    func createFence(_ id: UInt32) -> Bool
    func createContextFence(_ fence: UInt64, context: UInt32, ring: UInt8) -> Bool
    // Guest memory in `vectors` for a blob that has it, which the renderer keeps until `detachBacking`; host memory
    // the context's commands made under the blob's id.
    func createBlob(_ blob: GPUBlob, context: UInt32, vectors: UnsafeMutablePointer<iovec>?, count: Int) -> Bool
    // At least `length` bytes of the blob's host memory, which stay until `unmapBlob`; nil when it has none to give.
    // `capset` is that of the context that made the blob.
    func mapBlob(_ id: UInt32, length: Int, capset: UInt32) -> GPUBlobMapping?
    // Before the resource goes, and only once the guest no longer sees the memory.
    func unmapBlob(_ id: UInt32)
    // At least `length` bytes of a blob's host memory for the display to read, which stay until the resource goes or
    // the renderer resets; nil when the renderer holds none the worker may read.
    func displayBytes(ofBlob id: UInt32, length: Int) -> UnsafeRawPointer?
    // `width` by `height` pixels in `order`, rows from the top `width` * 4 bytes apart, kept as the picture of the
    // scanout `index` until the next copy, `dropCopy` or a reset; a frame whose `copy` names the scanout draws it.
    func copy(
        _ pixels: UnsafeRawBufferPointer, toScanout index: Int, width: Int, height: Int, order: GPUPixelOrder
    ) -> Bool
    // The blob's host memory as the picture of the scanout `index` in place of a copy: `width` by `height` pixels in
    // `order` from `offset`, rows `rowBytes` apart, read where the guest draws them until the next copy, show,
    // `dropCopy` or a reset. False when the renderer holds no memory of the blob that Metal reads in place.
    func show(
        blob id: UInt32, length: Int, offset: Int, rowBytes: Int, width: Int, height: Int, order: GPUPixelOrder,
        onScanout index: Int
    ) -> Bool
    func dropCopy(ofScanout index: Int)
    func poll()
    // Destroys every context and resource, and drops the scanouts' copies.
    func reset()

    // The Metal device the renderer draws with, which a presented texture and its event belong to.
    var metalDevice: (any MTLDevice)? { get }
    // Draws the frame over the whole of `texture`, and has the GPU signal `event` with `value` once it is drawn.
    func present(_ frame: GPUFrame, into texture: any MTLTexture, signal event: any MTLSharedEvent, value: UInt64)
        -> Bool
    // The frame of a scanout scaled to `width` by `height`, into `buffer` as `GPUPixels` has it.
    func read(_ frame: GPUFrame, width: Int, height: Int, into buffer: UnsafeMutableRawBufferPointer) -> Bool
}

// A blob's host memory as the renderer maps it in the worker.
public struct GPUBlobMapping {
    public var bytes: UnsafeMutableRawPointer
    public var length: Int
    // VIRTIO_GPU_MAP_CACHE_*, how the guest is to cache it; none when the renderer said nothing.
    public var cache: UInt32

    public init(bytes: UnsafeMutableRawPointer, length: Int, cache: UInt32) {
        self.bytes = bytes
        self.length = length
        self.cache = cache
    }
}

// The device's host-visible region (VIRTIO_GPU_SHM_ID_HOST_VISIBLE): host memory mapped at offsets the guest picks.
public protocol GPUSharedMemory: AnyObject, Sendable {
    var size: UInt64 { get }
    // What a map's offset and length are whole multiples of: the Mac's page, or a smaller page of the guest's addresses.
    var page: UInt64 { get }
    // `done` gets nil once the guest sees `length` bytes of `bytes` at `offset`, or why not; on any thread.
    func map(
        _ bytes: UnsafeMutableRawPointer, at offset: UInt64, length: UInt64,
        done: @escaping @Sendable ((any Error)?) -> Void)
    // `done` gets nil once the guest no longer sees the memory at `offset`, and an error only for a machine that is
    // gone, whose guest sees nothing either.
    func unmap(at offset: UInt64, length: UInt64, done: @escaping @Sendable ((any Error)?) -> Void)
}

// Guest memory a backing points at, which `owner`, such as a VZGuestMemoryMapping, keeps mapped meanwhile.
public struct GPUMemoryRegion: @unchecked Sendable {
    // The pointer is guest RAM the owner maps; a region moves to the renderer's thread once and is used only there.
    public let bytes: UnsafeMutableRawPointer
    public let length: Int
    public let owner: AnyObject

    public init(bytes: UnsafeMutableRawPointer, length: Int, owner: AnyObject) {
        self.bytes = bytes
        self.length = length
        self.owner = owner
    }
}

extension GPUMemoryRegion {
    // Each entry's guest memory as `map` maps it, those of no length left out; nil when any lies outside RAM.
    public static func map(
        _ entries: [GPUMemoryEntry], with map: (_ address: UInt64, _ length: Int) -> GPUMemoryRegion?
    ) -> [GPUMemoryRegion]? {
        var regions: [GPUMemoryRegion] = []
        regions.reserveCapacity(entries.count)
        for entry in entries where entry.length > 0 {
            guard !entry.address.addingReportingOverflow(UInt64(entry.length)).overflow,
                let region = map(entry.address, Int(entry.length)), region.length == Int(entry.length)
            else { return nil }
            regions.append(region)
        }
        return regions
    }
}
