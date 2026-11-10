import Foundation
import Metal
import Synchronization

// The device on a thread of its own; replies come on it, a fenced one once the renderer finished its work.
public final class VirglGPU: @unchecked Sendable {
    // `device` is set and used on `thread` alone; `isRunning` guards itself and says whether the thread takes jobs.
    private let thread: RendererThread
    private var device: VirglDevice?
    private let isRunning = Mutex(false)
    private let width: Int
    private let height: Int
    private let edid: [UInt8]?
    private let limits: GPULimits
    private let hostVisible: Bool
    // Counts what the display showed, which the device bumps on the renderer's thread and the window reads on its own.
    private let frames = Atomic<UInt64>(0)
    private let displayReads = Mutex<(@Sendable () -> Void)?>(nil)
    // Set once by `start`, before the GPU takes jobs.
    public private(set) var metalDevice: (any MTLDevice)?
    // The capability sets the renderer fills, which the device offers.
    public private(set) var capsets: [UInt32] = []

    // The scanout's preferred size, which GET_DISPLAY_INFO tells, and its EDID, if any.
    public init(width: Int, height: Int, edid: [UInt8]?, limits: GPULimits = .standard, hostVisible: Bool = false) {
        self.width = width
        self.height = height
        self.edid = edid
        self.limits = limits
        self.hostVisible = hostVisible
        thread = RendererThread(name: "com.osmates.gpu.renderer")
    }

    // A GPU dropped without `stop` still lets its renderer go on the renderer's thread, where its contexts live.
    deinit {
        let released = Released(device)
        device = nil
        thread.async { released.device = nil }
        thread.finish()
    }

    public var requestLimit: Int { limits.requestBytes }

    // Makes the renderer on the GPU's thread, where it stays.
    public func start(renderer makeRenderer: @escaping @Sendable () throws -> any GPURenderer) throws {
        // The thread may still finish a batch after the GPU is gone.
        thread.isWaiting = { [weak self] in self?.device?.isWaitingForFences == true }
        thread.poll = { [weak self] in self?.device?.poll() }
        thread.start()
        let failure: String? = thread.sync { [self] in
            do {
                let renderer = try makeRenderer()
                let device = VirglDevice(
                    renderer: renderer, width: width, height: height, edid: edid, limits: limits,
                    hostVisible: hostVisible)
                device.frameChanged = { [weak self] in self?.frames.add(1, ordering: .releasing) }
                device.displayRead = { [weak self] in self?.displayReads.withLock { $0 }?() }
                device.schedule = { [thread] job in thread.async(job) }
                self.device = device
                metalDevice = renderer.metalDevice
                capsets = device.capsets
                return nil
            } catch {
                return String(describing: error)
            }
        }
        if let failure {
            thread.finish()
            throw GPUStartError(reason: failure)
        }
        isRunning.withLock { $0 = true }
    }

    // The features the driver took.
    public func driverReady(features: GPUFeatures) {
        thread.async { [self] in device?.features = features }
    }

    // The host-visible region blobs are mapped into, once the machine has it.
    public func attach(sharedMemory: any GPUSharedMemory) {
        thread.async { [self] in device?.sharedMemory = sharedMemory }
    }

    public func execute(
        _ request: GPURequest, on queue: GPUQueue, backing: [GPUMemoryRegion]? = nil,
        reply: @escaping @Sendable (Data) -> Void
    ) {
        guard isRunning.withLock({ $0 }) else {
            return reply(GPUReply.header(GPUResponse.unspecified, for: request.header))
        }
        thread.async { [self] in
            guard let device else { return reply(GPUReply.header(GPUResponse.unspecified, for: request.header)) }
            device.execute(request, on: queue, backing: backing, deliver: reply)
        }
    }

    // A request the transport could not decode: its reply keeps its place among the fenced ones.
    public func refuse(_ header: GPURequest.Header, with type: UInt32, reply: @escaping @Sendable (Data) -> Void) {
        guard isRunning.withLock({ $0 }) else { return reply(GPUReply.header(type, for: header)) }
        thread.async { [self] in
            guard let device else { return reply(GPUReply.header(type, for: header)) }
            device.refuse(header, with: type, deliver: reply)
        }
    }

    // Waits until the renderer let go of the guest's memory; replies still waiting are dropped. The rest goes once the
    // host unmapped what the guest saw of the Mac's memory, and requests wait till then.
    public func reset() {
        guard isRunning.withLock({ $0 }) else { return }
        thread.sync { [self] in device?.reset() }
    }

    // Ends the renderer and its thread once the machine stopped, without waiting for the host.
    public func stop() {
        let wasRunning = isRunning.withLock { running in
            defer { running = false }
            return running
        }
        guard wasRunning else { return }
        thread.sync { [self] in
            device?.stop()
            device = nil
        }
        thread.finish()
    }

    public var counters: GPUCounters {
        guard isRunning.withLock({ $0 }) else { return GPUCounters() }
        return thread.sync { [self] in device?.counters ?? GPUCounters() }
    }

    public var scanout: GPUScanout? {
        guard isRunning.withLock({ $0 }) else { return nil }
        return thread.sync { [self] in device?.scanout }
    }

    // MARK: - Display

    // Changes each time the display shows something new.
    public var generation: UInt64 {
        frames.load(ordering: .acquiring)
    }

    // Called on the renderer's thread when the guest's driver read a display that `setDisplay` changed.
    public func onDisplayRead(_ handler: (@Sendable () -> Void)?) {
        displayReads.withLock { $0 = handler }
    }

    // The size GET_DISPLAY_INFO tells from now on, with its EDID; `done` once the device has them.
    public func setDisplay(width: Int, height: Int, edid: [UInt8]?, done: @escaping @Sendable () -> Void) {
        guard isRunning.withLock({ $0 }) else { return done() }
        thread.async { [self] in
            device?.setDisplay(width: width, height: height, edid: edid)
            done()
        }
    }

    // After the requests before; the GPU signals `event` with `value` once it drew, when `done` says it presented.
    public func present(
        into texture: any MTLTexture, signal event: any MTLSharedEvent, value: UInt64,
        done: @escaping @Sendable (Bool) -> Void
    ) {
        guard isRunning.withLock({ $0 }) else { return done(false) }
        let target = PresentTarget(texture: texture, event: event)
        thread.async { [self] in
            guard let device else { return done(false) }
            done(device.present(into: target.texture, signal: target.event, value: value))
        }
    }

    // After the requests before; `done` runs on the renderer's thread, nil when it failed or the GPU stopped.
    public func read(width: Int, height: Int, done: @escaping @Sendable (GPUPixels?) -> Void) {
        guard isRunning.withLock({ $0 }) else { return done(nil) }
        thread.async { [self] in done(device?.read(width: width, height: height)) }
    }

    public func read(width: Int, height: Int) async -> GPUPixels? {
        await withCheckedContinuation { continuation in
            read(width: width, height: height) { continuation.resume(returning: $0) }
        }
    }

    // Once the renderer's thread has done what was asked of it before.
    public func afterQueuedWork(_ done: @escaping @Sendable () -> Void) {
        guard isRunning.withLock({ $0 }) else { return done() }
        thread.async(done)
    }
}

// A texture and its event on their way to the renderer's thread, which alone draws into the texture until the event.
private struct PresentTarget: @unchecked Sendable {
    let texture: any MTLTexture
    let event: any MTLSharedEvent
}

public struct GPUStartError: Error, CustomStringConvertible {
    public var reason: String

    public var description: String { "The GPU's renderer did not start: \(reason)" }
}

// A device on its way to the renderer's thread, which alone uses it.
private final class Released: @unchecked Sendable {
    var device: VirglDevice?

    init(_ device: VirglDevice?) {
        self.device = device
    }
}
