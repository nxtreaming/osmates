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
    public private(set) var lastError: String?
    public private(set) var logLines = 0
    public private(set) var host = ""
    public private(set) var metalDevice: (any MTLDevice)?

    // ANGLE goes in before libepoxy looks for EGL by name, which ends the process when it finds none.
    public init(
        libraries folder: URL, context: Limits = .context, total: Limits = .total, shader: ShaderLimits = .mesa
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
        let cookie = Unmanaged.passUnretained(self).toOpaque()
        let result = osm_virgl_start(
            cookie,
            { cookie, fence in
                guard let cookie else { return }
                Unmanaged<VirglRenderer>.fromOpaque(cookie).takeUnretainedValue().fenceSignaled?(fence)
            },
            { cookie, level, message in
                guard let cookie, let message else { return }
                let renderer = Unmanaged<VirglRenderer>.fromOpaque(cookie).takeUnretainedValue()
                renderer.log(Int(level), String(cString: message))
            })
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
    }

    deinit {
        osm_virgl_stop()
        Self.isRunning.withLock { $0 = false }
    }

    // Contexts of newer OpenGL ES than 3.0 are refused without a try; these are the 3.0 ones that failed.
    public var refusedContexts: Int { Int(osm_virgl_refused_contexts()) }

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

    public func createContext(_ id: UInt32, name: Data) -> Bool {
        let terminated = [UInt8](name) + [0]
        return attempt {
            terminated.withUnsafeBufferPointer { bytes in
                bytes.withMemoryRebound(to: CChar.self) {
                    virgl_renderer_context_create(id, UInt32(name.count), $0.baseAddress)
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

    public func poll() {
        virgl_renderer_poll()
    }

    public func reset() {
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

    // A scale that keeps each guest pixel a whole square stays sharp; any other is filtered.
    static func bridged(_ frame: GPUFrame, width: Int, height: Int) -> osm_virgl_frame {
        let scanout = frame.scanout
        let rectangle = scanout?.rectangle ?? GPURectangle(x: 0, y: 0, width: 0, height: 0)
        let cursor = frame.cursor
        return osm_virgl_frame(
            resource: scanout?.resource ?? 0, x: rectangle.x, y: rectangle.y, width: rectangle.width,
            height: rectangle.height, cursor: cursor?.resource ?? 0, cursor_x: cursor?.x ?? 0, cursor_y: cursor?.y ?? 0,
            cursor_width: cursor?.width ?? 0, cursor_height: cursor?.height ?? 0,
            smooth: !rectangle.scalesWhole(toWidth: width, height: height))
    }
}
