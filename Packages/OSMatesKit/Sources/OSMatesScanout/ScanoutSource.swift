import Metal
import OSMatesGPU

// What a scanout's presenter and readers ask of the GPU that renders it, on either engine.
public protocol ScanoutSource: AnyObject, Sendable {
    // The device the renderer draws with, which a presented texture and its event belong to; nil until it runs.
    var metalDevice: (any MTLDevice)? { get }
    // Changes each time the scanout shows something new.
    var generation: UInt64 { get }
    // The virgl format of the resource the scanout shows, nil while it shows none (ADR-0206).
    var scanoutFormat: UInt32? { get }
    // The machine's EDID says HDR.
    var highDynamicRange: Bool { get }
    // After the requests before; the GPU signals `event` with `value` once it drew, when `done` says it presented.
    // Without `cursor` the frame leaves the guest's cursor out, as while the Mac's pointer wears it (ADR-0226).
    func present(
        into texture: any MTLTexture, signal event: any MTLSharedEvent, value: UInt64, cursor: Bool,
        done: @escaping @Sendable (Bool) -> Void)
    // After the requests before, the scanout scaled to `width` by `height`; nil when the renderer failed or stopped.
    func read(width: Int, height: Int, done: @escaping @Sendable (GPUPixels?) -> Void)
    // Once the renderer did what was asked of it before.
    func afterQueuedWork(_ done: @escaping @Sendable () -> Void)
}

extension ScanoutSource {
    public func read(width: Int, height: Int) async -> GPUPixels? {
        await withCheckedContinuation { continuation in
            read(width: width, height: height) { continuation.resume(returning: $0) }
        }
    }
}

extension VirglGPU: ScanoutSource {}

// One scanout of a GPU of several, as the engine's displays show them (ADR-0188).
extension VirglScanout: ScanoutSource {}
