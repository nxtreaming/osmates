import CVirgl
import Darwin
import Foundation
import Metal
import OSMatesGPU
import OSMatesVirglBridge
import os

public enum VirglRendererError: Error, CustomStringConvertible {
    case libraryMissing(String, String)
    case alreadyRunning
    case failed(String)

    public var description: String {
        switch self {
        case .libraryMissing(let name, let reason): "ANGLE's \(name) did not load: \(reason)"
        case .alreadyRunning: "another GPU renderer runs in this process"
        case .failed(let reason): reason
        }
    }
}

// One at a time, as virglrenderer keeps its state in the process; made, used and released on the renderer thread.
public final class VirglRenderer: GPURenderer {
    // vrend counts what the guest's streams make it hold, and fails the context whose stream would pass a limit.
    public struct Limits: Equatable, Sendable {
        // GL contexts: each context's own and the sub-contexts its streams make.
        public var subContexts: Int
        // Objects, with the transform feedback object vrend keeps for each set of streamout targets.
        public var objects: Int
        // TGSI text of the shaders vrend keeps and of those still arriving, and the tokens of one it parses.
        public var shaderBytes: Int

        public init(subContexts: Int, objects: Int, shaderBytes: Int) {
            self.subContexts = subContexts
            self.objects = objects
            self.shaderBytes = shaderBytes
        }

        // All contexts together: a 2880 by 1800 desktop with a browser holds a few thousand objects.
        public static let total = Limits(subContexts: 256, objects: 1 << 18, shaderBytes: 256 << 20)
        // One context, a guest process: half the total, so a runaway program leaves the desktop room to draw.
        public static let context = Limits(subContexts: 128, objects: 1 << 17, shaderBytes: 128 << 20)
    }

    // One shader, which also bounds the GLSL vrend writes from it and ANGLE compiles.
    public struct ShaderLimits: Equatable, Sendable {
        // The TGSI text it declares.
        public var textBytes: Int
        // The tokens vrend parses that text into.
        public var tokens: Int

        public init(textBytes: Int, tokens: Int) {
            self.textBytes = textBytes
            self.tokens = tokens
        }

        // Mesa's virgl driver writes a shader's TGSI text into 16 MiB at most, and no more tokens than characters.
        public static let mesa = ShaderLimits(textBytes: 1 << 24, tokens: 1 << 24)
    }

    // ANGLE's libraries, which a bundle embeds side by side: libEGL opens libGLESv2 from its own folder.
    public static let libraries = ["libGLESv2.dylib", "libEGL.dylib"]
    // Lines of virglrenderer's log, warnings and errors, kept in the system log; later ones are counted.
    static let loggedLines = 200
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "gpu")
    private static let isRunning = OSAllocatedUnfairLock(initialState: false)

    public var fenceSignaled: ((UInt32) -> Void)?
    public var contextFenceSignaled: ((_ context: UInt32, _ ring: UInt8, _ fence: UInt64) -> Void)?
    public private(set) var lastError: String?
    public private(set) var logLines = 0
    public private(set) var host = ""
    public private(set) var metalDevice: (any MTLDevice)?
    // Blobs the guest maps; one of an exported shared memory object is the worker's own mapping of it.
    private var mappings: [UInt32: (bytes: UnsafeMutableRawPointer, length: Int, isOwn: Bool)] = [:]
    // Shared memory of blobs a scanout shows, mapped for reading alone, until the resource goes.
    private var displayMappings: [UInt32: (bytes: UnsafeMutableRawPointer, length: Int)] = [:]
    // The same memory as a Metal buffer, which a scanout's texture reads in place; the buffer unmaps it once Metal and
    // ANGLE let go of it, as a present may still read it when the resource goes.
    private var shownBuffers: [UInt32: any MTLBuffer] = [:]
    // Each scanout's texture over a blob, kept while the bridge's slot shows it.
    private var shownTextures: [Int: any MTLTexture] = [:]
    // Blobs ANGLE could not take in place, which the device copies from then on.
    private var unshowable: Set<UInt32> = []
    private var renderServer: RenderServer?
    // A renderer that failed before it claimed the process's one renderer leaves the running one alone as it goes.
    private var holdsClaim = false
    // The process Venus runs in, which virglrenderer asks for as it starts.
    public private(set) var renderServerProcess: RenderServerProcess?

    // ANGLE goes in before libepoxy looks for EGL by name, which ends the process when it finds none. `sharesImages`
    // keeps the textures a guest shares in shared memory that its Vulkan contexts import (ADR-0193 point 11).
    // `direct3D12` lets Direct3D contexts reach DXMT's Direct3D 12, which the capability set offers where DXMT exports
    // it; only a Debug build's switch asks for it (ADR-0193's Windows amendment).
    public init(
        libraries folder: URL, renderServer: RenderServer? = nil, sharesImages: Bool = false, direct3D12: Bool = false,
        context: Limits = .context, total: Limits = .total, shader: ShaderLimits = .mesa
    ) throws {
        for name in Self.libraries {
            guard dlopen(folder.appending(path: name).path, RTLD_NOW | RTLD_LOCAL) != nil else {
                throw VirglRendererError.libraryMissing(name, dlerror().map { String(cString: $0) } ?? "unknown")
            }
        }
        let claimed = Self.isRunning.withLock { running in
            defer { running = true }
            return !running
        }
        guard claimed else { throw VirglRendererError.alreadyRunning }
        holdsClaim = true
        if let renderServer, let reason = renderServer.unavailability() {
            Self.logger.notice("Venus is off: \(reason, privacy: .public)")
        } else {
            self.renderServer = renderServer
        }
        let direct3D12Library = direct3D12 ? self.renderServer?.direct3D?.path : nil
        let cookie = Unmanaged.passUnretained(self).toOpaque()
        let result = osm_virgl_start(
            cookie,
            { cookie, fence in
                guard let cookie else { return }
                Unmanaged<VirglRenderer>.fromOpaque(cookie).takeUnretainedValue().fenceSignaled?(fence)
            },
            { cookie, context, ring, fence in
                guard let cookie, let ring = UInt8(exactly: ring) else { return }
                Unmanaged<VirglRenderer>.fromOpaque(cookie).takeUnretainedValue().contextFenceSignaled?(
                    context, ring, fence)
            },
            { cookie, level, message in
                guard let cookie, let message else { return }
                let renderer = Unmanaged<VirglRenderer>.fromOpaque(cookie).takeUnretainedValue()
                renderer.log(Int(level), String(cString: message))
            },
            self.renderServer == nil
                ? nil
                : { cookie in
                    guard let cookie else { return -1 }
                    return Unmanaged<VirglRenderer>.fromOpaque(cookie).takeUnretainedValue().launchRenderServer()
                }, self.renderServer?.direct3D != nil, direct3D12Library, sharesImages)
        if !osm_virgl_has_venus() {
            renderServerProcess?.stop()
            renderServerProcess = nil
        }
        guard result == 0 else {
            Self.isRunning.withLock { $0 = false }
            throw VirglRendererError.failed(String(cString: osm_virgl_failure()))
        }
        var limits = virgl_renderer_limits(
            version: VIRGL_RENDERER_LIMITS_VERSION, context_sub_contexts: UInt32(clamping: context.subContexts),
            total_sub_contexts: UInt32(clamping: total.subContexts), context_objects: UInt32(clamping: context.objects),
            total_objects: UInt32(clamping: total.objects), context_shader_bytes: UInt64(clamping: context.shaderBytes),
            total_shader_bytes: UInt64(clamping: total.shaderBytes),
            shader_text_bytes: UInt32(clamping: shader.textBytes), shader_tokens: UInt32(clamping: shader.tokens))
        guard virgl_renderer_set_limits(&limits) == 0 else {
            osm_virgl_stop()
            Self.isRunning.withLock { $0 = false }
            throw VirglRendererError.failed("virglrenderer took no limits")
        }
        host = String(cString: osm_virgl_host())
        metalDevice = osm_virgl_metal_device().flatMap {
            Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() as? any MTLDevice
        }
        Self.logger.notice("The GPU renderer started: \(self.host, privacy: .public)")
        if let direct3D12Library, hasDirect3D {
            if direct3DCapabilities & GPUProtocol.Capset.direct3D12 != 0 {
                Self.logger.notice("Direct3D contexts may use Direct3D 12, which a Debug build's switch asks for")
            } else {
                Self.logger.notice(
                    "Direct3D 12 stays off: \(direct3D12Library, privacy: .public) exports no D3D12CreateDevice")
            }
        }
    }

    // The renderer closes its sockets to the render server first, which ends the server's contexts' processes.
    deinit {
        guard holdsClaim else { return }
        for mapping in mappings.values where mapping.isOwn {
            munmap(mapping.bytes, mapping.length)
        }
        for mapping in displayMappings.values {
            munmap(mapping.bytes, mapping.length)
        }
        renderServerProcess?.willStop()
        osm_virgl_stop()
        renderServerProcess?.stop()
        Self.isRunning.withLock { $0 = false }
    }

    private func launchRenderServer() -> Int32 {
        guard let renderServer, renderServerProcess == nil else { return -1 }
        do {
            let (process, socket) = try RenderServerProcess.launch(renderServer)
            renderServerProcess = process
            return socket
        } catch {
            Self.logger.error("Venus is off: \(String(describing: error), privacy: .public)")
            return -1
        }
    }

    public var hasVenus: Bool { osm_virgl_has_venus() }

    public var hasDirect3D: Bool { osm_virgl_has_direct3d() }

    private func log(_ level: Int, _ message: String) {
        let line = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if level >= Int(VIRGL_LOG_LEVEL_ERROR.rawValue) {
            lastError = line
        }
        guard level >= Int(VIRGL_LOG_LEVEL_WARNING.rawValue) else {
            Self.logger.debug("virglrenderer: \(line, privacy: .public)")
            return
        }
        logLines += 1
        guard logLines <= Self.loggedLines else { return }
        if level >= Int(VIRGL_LOG_LEVEL_ERROR.rawValue) {
            Self.logger.error("virglrenderer: \(line, privacy: .public)")
        } else {
            Self.logger.notice("virglrenderer: \(line, privacy: .public)")
        }
    }

    // What the renderer says of a call starts with it.
    private func attempt(_ call: () -> Int32) -> Bool {
        lastError = nil
        return call() == 0
    }

    // VIRGL always, VIRGL2 when vrend has a version of it, as QEMU offers them, VENUS while the server runs, and the
    // Direct3D set while it runs DXMT.
    public var capsets: [UInt32] {
        let virgl = [GPUProtocol.Capset.virgl, GPUProtocol.Capset.virgl2].filter { id in
            let capset = capset(id)
            return capset.size > 0 && (id == GPUProtocol.Capset.virgl || capset.version > 0)
        }
        let venus = hasVenus && capset(GPUProtocol.Capset.venus).size > 0
        let direct3D = hasDirect3D && capset(GPUProtocol.Capset.direct3D).size > 0
        return virgl + (venus ? [GPUProtocol.Capset.venus] : []) + (direct3D ? [GPUProtocol.Capset.direct3D] : [])
    }

    // The Direct3D set's capability word.
    var direct3DCapabilities: UInt32 {
        let size = capset(GPUProtocol.Capset.direct3D).size
        guard size >= 8 else { return 0 }
        var bytes = [UInt8](repeating: 0, count: size)
        bytes.withUnsafeMutableBytes { fillCapset(GPUProtocol.Capset.direct3D, version: 0, into: $0) }
        return bytes.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) }
    }

    public func capset(_ id: UInt32) -> (version: UInt32, size: Int) {
        var version: UInt32 = 0
        var size: UInt32 = 0
        virgl_renderer_get_cap_set(id, &version, &size)
        return (version, Int(size))
    }

    public func fillCapset(_ id: UInt32, version: UInt32, into buffer: UnsafeMutableRawBufferPointer) {
        guard let base = buffer.baseAddress, buffer.count >= capset(id).size else { return }
        virgl_renderer_fill_caps(id, version, base)
    }

    public func createResource(_ resource: GPUResourceDescription) -> Bool {
        var arguments = virgl_renderer_resource_create_args(
            handle: resource.resource, target: resource.target, format: resource.format, bind: resource.bind,
            width: resource.width, height: resource.height, depth: resource.depth, array_size: resource.arraySize,
            last_level: resource.lastLevel, nr_samples: resource.samples, flags: resource.flags)
        return attempt { virgl_renderer_resource_create(&arguments, nil, 0) }
    }

    public func rowBytes(ofResource id: UInt32) -> Int? {
        var info = virgl_renderer_resource_info()
        guard virgl_renderer_resource_get_info(Int32(bitPattern: id), &info) == 0, info.stride > 0 else { return nil }
        return Int(info.stride)
    }

    public func destroyResource(_ id: UInt32) {
        if let mapping = displayMappings.removeValue(forKey: id) {
            munmap(mapping.bytes, mapping.length)
        }
        shownBuffers[id] = nil
        unshowable.remove(id)
        virgl_renderer_resource_unref(id)
    }

    public func attachBacking(_ vectors: UnsafeMutablePointer<iovec>, count: Int, toResource id: UInt32) -> Bool {
        guard let count = Int32(exactly: count) else { return false }
        return attempt { virgl_renderer_resource_attach_iov(Int32(bitPattern: id), vectors, count) }
    }

    public func detachBacking(fromResource id: UInt32) {
        var vectors: UnsafeMutablePointer<iovec>?
        var count: Int32 = 0
        virgl_renderer_resource_detach_iov(Int32(bitPattern: id), &vectors, &count)
    }

    public func createContext(_ id: UInt32, name: Data, capset: UInt32) -> Bool {
        let terminated = [UInt8](name) + [0]
        return attempt {
            terminated.withUnsafeBufferPointer { bytes in
                bytes.withMemoryRebound(to: CChar.self) {
                    capset == 0
                        ? virgl_renderer_context_create(id, UInt32(name.count), $0.baseAddress)
                        : virgl_renderer_context_create_with_flags(id, capset, UInt32(name.count), $0.baseAddress)
                }
            }
        }
    }

    public func destroyContext(_ id: UInt32) {
        virgl_renderer_context_destroy(id)
    }

    public func attach(resource: UInt32, toContext context: UInt32) {
        virgl_renderer_ctx_attach_resource(Int32(bitPattern: context), Int32(bitPattern: resource))
    }

    public func detach(resource: UInt32, fromContext context: UInt32) {
        virgl_renderer_ctx_detach_resource(Int32(bitPattern: context), Int32(bitPattern: resource))
    }

    public func transfer(_ transfer: GPUTransfer, context: UInt32, toHost: Bool) -> Bool {
        guard transfer.level <= UInt32(Int32.max) else { return false }
        let box = transfer.box
        return attempt {
            osm_virgl_transfer(
                transfer.resource, context, transfer.level, transfer.stride, transfer.layerStride, box.x, box.y, box.z,
                box.width, box.height, box.depth, transfer.offset, toHost)
        }
    }

    public func submit(_ commands: UnsafeRawBufferPointer, toContext id: UInt32) -> Bool {
        guard let base = commands.baseAddress, let words = Int32(exactly: commands.count / 4) else { return false }
        return attempt {
            virgl_renderer_submit_cmd(UnsafeMutableRawPointer(mutating: base), Int32(bitPattern: id), words)
        }
    }

    public func createFence(_ id: UInt32) -> Bool {
        attempt { virgl_renderer_create_fence(Int32(bitPattern: id), 0) }
    }

    // Mergeable, as QEMU makes them: a later fence signalled covers the ring's earlier ones.
    public func createContextFence(_ fence: UInt64, context: UInt32, ring: UInt8) -> Bool {
        attempt {
            virgl_renderer_context_create_fence(
                context, UInt32(VIRGL_RENDERER_FENCE_FLAG_MERGEABLE), UInt32(ring), fence)
        }
    }

    public func createBlob(_ blob: GPUBlob, context: UInt32, vectors: UnsafeMutablePointer<iovec>?, count: Int)
        -> Bool
    {
        guard let count = UInt32(exactly: count) else { return false }
        var arguments = virgl_renderer_resource_create_blob_args(
            res_handle: blob.resource, ctx_id: context, blob_mem: blob.memory, blob_flags: blob.flags,
            blob_id: blob.id, size: blob.size, iovecs: vectors, num_iovs: count)
        return attempt { virgl_renderer_resource_create_blob(&arguments) }
    }

    // Exported shared memory, as the render server's word is the guest's; vrend's blobs also take vrend's own map, as
    // QEMU takes it.
    public func mapBlob(_ id: UInt32, length: Int, capset: UInt32) -> GPUBlobMapping? {
        guard mappings[id] == nil, length > 0 else { return nil }
        var cache: UInt32 = 0
        if virgl_renderer_resource_get_map_info(id, &cache) != 0 {
            cache = 0
        }
        var type: UInt32 = 0
        var descriptor: Int32 = -1
        if virgl_renderer_resource_export_blob(id, &type, &descriptor) == 0, descriptor >= 0 {
            defer { close(descriptor) }
            guard let bytes = mapShared(descriptor, type: type, length: length) else { return nil }
            mappings[id] = (bytes, length, true)
            return GPUBlobMapping(bytes: bytes, length: length, cache: cache)
        }
        guard Self.vrendCapsets.contains(capset) else { return nil }
        var mapped: UnsafeMutableRawPointer?
        var size: UInt64 = 0
        guard virgl_renderer_resource_map(id, &mapped, &size) == 0, let mapped else { return nil }
        mappings[id] = (mapped, Int(clamping: size), false)
        return GPUBlobMapping(bytes: mapped, length: Int(clamping: size), cache: cache)
    }

    private static let vrendCapsets: Set<UInt32> = [0, GPUProtocol.Capset.virgl, GPUProtocol.Capset.virgl2]

    private func mapShared(
        _ descriptor: Int32, type: UInt32, length: Int, protection: Int32 = PROT_READ | PROT_WRITE
    ) -> UnsafeMutableRawPointer? {
        var status = stat()
        // Past the object's end the guest would fault.
        guard type == UInt32(VIRGL_RENDERER_BLOB_FD_TYPE_SHM), fstat(descriptor, &status) == 0,
            status.st_size >= off_t(length)
        else { return nil }
        let bytes = mmap(nil, length, protection, MAP_SHARED, descriptor, 0)
        guard let bytes, bytes != MAP_FAILED else { return nil }
        return bytes
    }

    // The guest's own map when it has one, else the exported shared memory object, read-only; never vrend's map or a
    // descriptor of another kind, as the render server's word is the guest's (ADR-0166 point 5).
    public func displayBytes(ofBlob id: UInt32, length: Int) -> UnsafeRawPointer? {
        guard length > 0 else { return nil }
        if let mapping = mappings[id], mapping.isOwn, mapping.length >= length {
            return UnsafeRawPointer(mapping.bytes)
        }
        if let mapping = displayMappings[id] {
            return mapping.length >= length ? UnsafeRawPointer(mapping.bytes) : nil
        }
        var type: UInt32 = 0
        var descriptor: Int32 = -1
        guard virgl_renderer_resource_export_blob(id, &type, &descriptor) == 0, descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        guard let bytes = mapShared(descriptor, type: type, length: length, protection: PROT_READ) else { return nil }
        displayMappings[id] = (bytes, length)
        return UnsafeRawPointer(bytes)
    }

    public func copy(
        _ pixels: UnsafeRawBufferPointer, toScanout index: Int, width: Int, height: Int, order: GPUPixelOrder
    ) -> Bool {
        guard let base = pixels.baseAddress, let slot = UInt32(exactly: index), width > 0, height > 0,
            pixels.count >= width * height * 4
        else { return false }
        shownTextures[index] = nil
        let layout: UInt32 =
            switch order {
            case .bgra: OSM_VIRGL_COPY_BGRA
            case .rgba: OSM_VIRGL_COPY_RGBA
            case .rgb10a2: OSM_VIRGL_COPY_RGB10A2
            }
        return noted(osm_virgl_copy(slot, base, UInt32(clamping: width), UInt32(clamping: height), layout))
    }

    // Exported shared memory alone, as `displayBytes` reads it, in a texture Metal reads where the guest draws, at
    // offsets and row lengths of Metal's linear alignment.
    public func show(
        blob id: UInt32, length: Int, offset: Int, rowBytes: Int, width: Int, height: Int, order: GPUPixelOrder,
        onScanout index: Int
    ) -> Bool {
        guard let device = metalDevice, let slot = UInt32(exactly: index), width > 0, height > 0, length > 0,
            !unshowable.contains(id)
        else { return false }
        let format: MTLPixelFormat =
            switch order {
            case .bgra: .bgra8Unorm
            case .rgba: .rgba8Unorm
            case .rgb10a2: .rgb10a2Unorm
            }
        let alignment = device.minimumLinearTextureAlignment(for: format)
        guard offset >= 0, offset % alignment == 0, rowBytes % alignment == 0, rowBytes >= width * 4,
            offset + (height - 1) * rowBytes + width * 4 <= length,
            let buffer = shownBuffers[id] ?? sharedBuffer(ofBlob: id, length: length, on: device)
        else { return false }
        shownBuffers[id] = buffer
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        guard let texture = buffer.makeTexture(descriptor: descriptor, offset: offset, bytesPerRow: rowBytes),
            noted(
                osm_virgl_show(
                    slot, Unmanaged.passUnretained(texture as AnyObject).toOpaque(), UInt32(clamping: width),
                    UInt32(clamping: height)))
        else {
            unshowable.insert(id)
            Self.logger.notice(
                "Blob \(id, privacy: .public) is copied at each flush: \(self.lastError ?? "Metal made no texture of it", privacy: .public)"
            )
            return false
        }
        shownTextures[index] = texture
        return true
    }

    private func sharedBuffer(ofBlob id: UInt32, length: Int, on device: any MTLDevice) -> (any MTLBuffer)? {
        var type: UInt32 = 0
        var descriptor: Int32 = -1
        guard virgl_renderer_resource_export_blob(id, &type, &descriptor) == 0, descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        guard let bytes = mapShared(descriptor, type: type, length: length, protection: PROT_READ) else { return nil }
        guard
            let buffer = device.makeBuffer(
                bytesNoCopy: bytes, length: length, options: .storageModeShared,
                deallocator: { bytes, length in munmap(bytes, length) })
        else {
            munmap(bytes, length)
            return nil
        }
        return buffer
    }

    public func dropCopy(ofScanout index: Int) {
        guard let slot = UInt32(exactly: index) else { return }
        osm_virgl_drop_copy(slot)
        shownTextures[index] = nil
    }

    public func unmapBlob(_ id: UInt32) {
        guard let mapping = mappings.removeValue(forKey: id) else { return }
        if mapping.isOwn {
            munmap(mapping.bytes, mapping.length)
        } else {
            virgl_renderer_resource_unmap(id)
        }
    }

    public func poll() {
        virgl_renderer_poll()
    }

    public func reset() {
        for (id, mapping) in mappings where !mapping.isOwn {
            virgl_renderer_resource_unmap(id)
        }
        for mapping in mappings.values where mapping.isOwn {
            munmap(mapping.bytes, mapping.length)
        }
        mappings.removeAll()
        for mapping in displayMappings.values {
            munmap(mapping.bytes, mapping.length)
        }
        displayMappings.removeAll()
        osm_virgl_drop_copies()
        shownTextures.removeAll()
        shownBuffers.removeAll()
        unshowable.removeAll()
        virgl_renderer_reset()
    }

    // MARK: - Display

    public func present(
        _ frame: GPUFrame, into texture: any MTLTexture, signal event: any MTLSharedEvent, value: UInt64
    )
        -> Bool
    {
        var drawn = Self.bridged(frame, width: texture.width, height: texture.height)
        let result = osm_virgl_present(
            &drawn, Unmanaged.passUnretained(texture as AnyObject).toOpaque(), UInt32(clamping: texture.width),
            UInt32(clamping: texture.height), Unmanaged.passUnretained(event as AnyObject).toOpaque(), value)
        return noted(result)
    }

    public func read(_ frame: GPUFrame, width: Int, height: Int, into buffer: UnsafeMutableRawBufferPointer) -> Bool {
        guard let base = buffer.baseAddress, buffer.count >= width * height * 4 else { return false }
        var drawn = Self.bridged(frame, width: width, height: height)
        return noted(osm_virgl_read(&drawn, UInt32(clamping: width), UInt32(clamping: height), base))
    }

    private func noted(_ result: Int32) -> Bool {
        guard result == 0 else {
            lastError = String(cString: osm_virgl_failure())
            return false
        }
        return true
    }

    // A scale that keeps each guest pixel a whole square stays sharp; any other is filtered. A copy holds the
    // scanout's rectangle alone, from its origin.
    static func bridged(_ frame: GPUFrame, width: Int, height: Int) -> osm_virgl_frame {
        let scanout = frame.scanout
        var rectangle = scanout?.rectangle ?? GPURectangle(x: 0, y: 0, width: 0, height: 0)
        let copy = scanout == nil ? nil : frame.copy.flatMap { UInt32(exactly: $0) }
        if copy != nil {
            rectangle = GPURectangle(x: 0, y: 0, width: rectangle.width, height: rectangle.height)
        }
        let cursor = frame.cursor
        return osm_virgl_frame(
            resource: copy == nil ? scanout?.resource ?? 0 : 0, x: rectangle.x, y: rectangle.y,
            width: rectangle.width, height: rectangle.height, cursor: cursor?.resource ?? 0, cursor_x: cursor?.x ?? 0,
            cursor_y: cursor?.y ?? 0, cursor_width: cursor?.width ?? 0, cursor_height: cursor?.height ?? 0,
            smooth: !rectangle.scalesWhole(toWidth: width, height: height), copy: copy.map { $0 + 1 } ?? 0)
    }
}
