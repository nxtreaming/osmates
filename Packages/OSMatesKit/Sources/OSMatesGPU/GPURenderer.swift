import Darwin
import Foundation
import Metal

// virglrenderer in the worker; the device's renderer thread makes every call, and `poll` signals fences on it.
public protocol GPURenderer: AnyObject {
    // The renderer's 32-bit fence ids, each signalled once its work and all before it are done.
    var fenceSignaled: ((UInt32) -> Void)? { get set }
    // What the renderer said of its last failure, for the log.
    var lastError: String? { get }

    func capset(_ id: UInt32) -> (version: UInt32, size: Int)
    func fillCapset(_ id: UInt32, version: UInt32, into buffer: UnsafeMutableRawBufferPointer)
    func createResource(_ resource: GPUResourceDescription) -> Bool
    // Bytes of a row of the resource's first level, which bounds what it holds; nil when the renderer cannot say.
    func rowBytes(ofResource id: UInt32) -> Int?
    func destroyResource(_ id: UInt32)
    // The renderer keeps the vectors until `detachBacking`.
    func attachBacking(_ vectors: UnsafeMutablePointer<iovec>, count: Int, toResource id: UInt32) -> Bool
    func detachBacking(fromResource id: UInt32)
    func createContext(_ id: UInt32, name: Data) -> Bool
    func destroyContext(_ id: UInt32)
    func attach(resource: UInt32, toContext context: UInt32)
    func detach(resource: UInt32, fromContext context: UInt32)
    // Context 0 for the 2D transfers.
    func transfer(_ transfer: GPUTransfer, context: UInt32, toHost: Bool) -> Bool
    func submit(_ commands: UnsafeRawBufferPointer, toContext id: UInt32) -> Bool
    func createFence(_ id: UInt32) -> Bool
    func poll()
    // Destroys every context and resource.
    func reset()

    // The Metal device the renderer draws with, which a presented texture and its event belong to.
    var metalDevice: (any MTLDevice)? { get }
    // Draws the frame over the whole of `texture`, and has the GPU signal `event` with `value` once it is drawn.
    func present(_ frame: GPUFrame, into texture: any MTLTexture, signal event: any MTLSharedEvent, value: UInt64)
        -> Bool
    // The frame of a scanout scaled to `width` by `height`, into `buffer` as `GPUPixels` has it.
    func read(_ frame: GPUFrame, width: Int, height: Int, into buffer: UnsafeMutableRawBufferPointer) -> Bool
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
