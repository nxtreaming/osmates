import Foundation
import Metal
import OSMatesDomain
import Synchronization

// The device on a thread of its own; replies come on it, a fenced one once the renderer finished its work.
public final class VirglGPU: @unchecked Sendable {
    // `device` is set and used on `thread` alone; `isRunning` guards itself and says whether the thread takes jobs.
    private let thread: RendererThread
    private var device: VirglDevice?
    private let isRunning = Mutex(false)
    private let displays: [GPUDisplay]
    public let limits: GPULimits
    private let hostVisible: Bool
    // A Windows guest's GPU, which offers the Direct3D capability set when the renderer fills it.
    private let direct3D: Bool
    // The machine's EDID says HDR, so its windows show a floating-point scanout in EDR (ADR-0206).
    public let highDynamicRange: Bool
    // Counts what the display showed, which the device bumps on the renderer's thread and the window reads on its own.
    private let frames = Atomic<UInt64>(0)
    // Each scanout's count, what each shows and the cursor, as the device last had them on the renderer's thread.
    private let shown: Mutex<Shown>
    // In a struct: a Debug build re-wraps a closure that is a Mutex's whole value at each withLock.
    private let handlers = Mutex(Handlers())
    // Set once by `start`, before the GPU takes jobs.
    public private(set) var metalDevice: (any MTLDevice)?
    // The capability sets the renderer fills, which the device offers.
    public private(set) var capsets: [UInt32] = []

    private struct Shown {
        var frames: [UInt64]
        var scanouts: [GPUScanout?]
        var cursors: [GPUCursor?]
    }

    private struct Handlers {
        var displayRead: (@Sendable () -> Void)?
        var displayChange: (@Sendable (_ scanout: Int, GPUDisplayChange) -> Void)?
        var cursorShape: (@Sendable (_ scanout: Int, GPUCursorShape?) -> Void)?
    }

    // The scanout's preferred size, which GET_DISPLAY_INFO tells, and its EDID, if any.
    public convenience init(
        width: Int, height: Int, edid: [UInt8]?, limits: GPULimits = .standard, hostVisible: Bool = false,
        direct3D: Bool = false, highDynamicRange: Bool = false
    ) {
        self.init(
            displays: [GPUDisplay(width: width, height: height, edid: edid)], limits: limits, hostVisible: hostVisible,
            direct3D: direct3D, highDynamicRange: highDynamicRange)
    }

    // A scanout for each display, 1 to 16 (ADR-0188).
    public init(
        displays: [GPUDisplay], limits: GPULimits = .standard, hostVisible: Bool = false, direct3D: Bool = false,
        highDynamicRange: Bool = false
    ) {
        precondition((1...GPUProtocol.scanoutSlots).contains(displays.count), "a GPU of \(displays.count) scanouts")
        self.displays = displays
        self.limits = limits
        self.hostVisible = hostVisible
        self.direct3D = direct3D
        self.highDynamicRange = highDynamicRange
        shown = Mutex(
            Shown(
                frames: Array(repeating: 0, count: displays.count),
                scanouts: Array(repeating: nil, count: displays.count),
                cursors: Array(repeating: nil, count: displays.count)))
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

    public var scanoutCount: Int { displays.count }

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
                    renderer: renderer, displays: displays, limits: limits, hostVisible: hostVisible,
                    direct3D: direct3D)
                device.frameChanged = { [weak self] in self?.frames.add(1, ordering: .releasing) }
                device.displayChanged = { [weak self] scanout, change in self?.noteChange(scanout, change) }
                device.displayRead = { [weak self] in self?.handlers.withLock { $0.displayRead }?() }
                device.cursorShaped = { [weak self] scanout, shape in
                    self?.handlers.withLock { $0.cursorShape }?(scanout, shape)
                }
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

    // A request as a queue gave it, copied out of guest memory once: decoded, its backing mapped with `map`, then run
    // or refused. Either engine's transport hands it here after checking its length.
    public func receive(
        _ bytes: Data, on queue: GPUQueue, map: (_ address: UInt64, _ length: Int) -> GPUMemoryRegion?,
        reply: @escaping @Sendable (Data) -> Void
    ) {
        // A header cut short claims no fence of the guest's.
        guard bytes.count >= GPURequest.Header.size else {
            return refuse(GPURequest.Header(type: 0), with: GPUResponse.unspecified, reply: reply)
        }
        let request: GPURequest
        do {
            request = try GPURequest(bytes)
        } catch {
            let response = (error as? GPURequestError)?.response ?? GPUResponse.unspecified
            return refuse(GPURequest.Header(bytes), with: response, reply: reply)
        }
        var backing: [GPUMemoryRegion]?
        switch request.command {
        case .attachBacking(_, let entries), .resourceCreateBlob(_, let entries):
            backing = GPUMemoryRegion.map(entries, with: map)
        default:
            break
        }
        execute(request, on: queue, backing: backing, reply: reply)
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

    // MARK: - Display

    // Changes each time the display shows something new.
    public var generation: UInt64 {
        frames.load(ordering: .acquiring)
    }

    // Changes each time the scanout shows something new; without waiting for the renderer.
    public func generation(ofScanout index: Int) -> UInt64 {
        shown.withLock { $0.frames.indices.contains(index) ? $0.frames[index] : 0 }
    }

    // The virgl format of what scanout 0 shows, nil while it shows nothing; without waiting for the renderer.
    public var scanoutFormat: UInt32? {
        shown(onScanout: 0)?.format
    }

    // What the scanout shows, as the device last had it; without waiting for the renderer.
    public func shown(onScanout index: Int) -> GPUScanout? {
        shown.withLock { $0.scanouts.indices.contains(index) ? $0.scanouts[index] : nil }
    }

    // The guest's cursor on a scanout, as the device last had it; each scanout has its own (ADR-0226).
    public func cursor(onScanout index: Int) -> GPUCursor? {
        shown.withLock { $0.cursors.indices.contains(index) ? $0.cursors[index] : nil }
    }

    // Where the guest's cursor points on a scanout, its hot spot kept inside the scanout's rectangle; nil while the
    // scanout shows no cursor (ADR-0113, ADR-0226).
    public func pointer(onScanout index: Int) -> (x: Int, y: Int)? {
        guard let shown = shown(onScanout: index), let cursor = cursor(onScanout: index) else { return nil }
        let (width, height) = (Int(shown.rectangle.width), Int(shown.rectangle.height))
        let x = Int(cursor.x) + Int(cursor.hotX)
        let y = Int(cursor.y) + Int(cursor.hotY)
        return (min(max(x, 0), width - 1), min(max(y, 0), height - 1))
    }

    // The resource and rectangle each set-up scanout shows, which the device's guess of the layout reads (ADR-0226).
    public var placements: [ScanoutPlacement] {
        (0..<scanoutCount).compactMap { index in
            shown(onScanout: index).map {
                ScanoutPlacement(
                    display: index, resource: $0.resource, x: Int($0.rectangle.x), y: Int($0.rectangle.y),
                    width: Int($0.rectangle.width), height: Int($0.rectangle.height))
            }
        }
    }

    // On the renderer's thread, where the device is.
    private func noteChange(_ index: Int, _ change: GPUDisplayChange) {
        guard let device else { return }
        let (scanouts, cursors) = (device.scanouts, device.cursors)
        shown.withLock { shown in
            if shown.frames.indices.contains(index) {
                shown.frames[index] &+= 1
            }
            shown.scanouts = scanouts
            shown.cursors = cursors
        }
        handlers.withLock { $0.displayChange }?(index, change)
    }

    // Called on the renderer's thread with each change of a scanout, after the counts above took it.
    public func onDisplayChange(_ handler: (@Sendable (_ scanout: Int, GPUDisplayChange) -> Void)?) {
        handlers.withLock { $0.displayChange = handler }
    }

    // Called on the renderer's thread with each scanout's new cursor shape, read once, and nil once it shows none
    // (ADR-0226).
    public func onCursorShape(_ handler: (@Sendable (_ scanout: Int, GPUCursorShape?) -> Void)?) {
        handlers.withLock { $0.cursorShape = handler }
    }

    // Called on the renderer's thread when the guest's driver read a display that `setDisplay` changed.
    public func onDisplayRead(_ handler: (@Sendable () -> Void)?) {
        handlers.withLock { $0.displayRead = handler }
    }

    // The size GET_DISPLAY_INFO tells from now on, with its EDID; `done` once the device has them.
    public func setDisplay(width: Int, height: Int, edid: [UInt8]?, done: @escaping @Sendable () -> Void) {
        setDisplay(GPUDisplay(width: width, height: height, edid: edid), scanout: 0, done: done)
    }

    // A scanout's; `done` on the renderer's thread, after the requests before.
    public func setDisplay(_ display: GPUDisplay, scanout index: Int, done: @escaping @Sendable () -> Void) {
        guard isRunning.withLock({ $0 }) else { return done() }
        thread.async { [self] in
            device?.setDisplay(display, scanout: index)
            done()
        }
    }

    // After the requests before; the GPU signals `event` with `value` once it drew, when `done` says it presented.
    // Without `cursor` the frame leaves the guest's cursor out, as while the Mac's pointer wears it (ADR-0226).
    public func present(
        into texture: any MTLTexture, signal event: any MTLSharedEvent, value: UInt64, cursor: Bool = true,
        done: @escaping @Sendable (Bool) -> Void
    ) {
        present(scanout: 0, into: texture, signal: event, value: value, cursor: cursor, done: done)
    }

    public func present(
        scanout index: Int, into texture: any MTLTexture, signal event: any MTLSharedEvent, value: UInt64,
        cursor: Bool = true, done: @escaping @Sendable (Bool) -> Void
    ) {
        guard isRunning.withLock({ $0 }) else { return done(false) }
        let target = PresentTarget(texture: texture, event: event)
        thread.async { [self] in
            guard let device else { return done(false) }
            done(
                device.present(
                    into: target.texture, signal: target.event, value: value, scanout: index, cursor: cursor))
        }
    }

    // After the requests before; `done` runs on the renderer's thread, nil when it failed or the GPU stopped.
    public func read(width: Int, height: Int, done: @escaping @Sendable (GPUPixels?) -> Void) {
        read(scanout: 0, width: width, height: height, done: done)
    }

    public func read(
        scanout index: Int, width: Int, height: Int, done: @escaping @Sendable (GPUPixels?) -> Void
    ) {
        guard isRunning.withLock({ $0 }) else { return done(nil) }
        thread.async { [self] in done(device?.read(width: width, height: height, scanout: index)) }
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

    // One scanout as a presenter and its readers see it.
    public func scanout(_ index: Int) -> VirglScanout {
        VirglScanout(gpu: self, index: index)
    }
}

// A scanout of a GPU of several, with what a presenter asks of the GPU for one (ADR-0188).
public final class VirglScanout: Sendable {
    public let gpu: VirglGPU
    public let index: Int

    init(gpu: VirglGPU, index: Int) {
        self.gpu = gpu
        self.index = index
    }

    public var metalDevice: (any MTLDevice)? { gpu.metalDevice }

    public var generation: UInt64 { gpu.generation(ofScanout: index) }

    public var scanoutFormat: UInt32? { gpu.shown(onScanout: index)?.format }

    public var highDynamicRange: Bool { gpu.highDynamicRange }

    public func present(
        into texture: any MTLTexture, signal event: any MTLSharedEvent, value: UInt64, cursor: Bool = true,
        done: @escaping @Sendable (Bool) -> Void
    ) {
        gpu.present(scanout: index, into: texture, signal: event, value: value, cursor: cursor, done: done)
    }

    public func read(width: Int, height: Int, done: @escaping @Sendable (GPUPixels?) -> Void) {
        gpu.read(scanout: index, width: width, height: height, done: done)
    }

    public func afterQueuedWork(_ done: @escaping @Sendable () -> Void) {
        gpu.afterQueuedWork(done)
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
