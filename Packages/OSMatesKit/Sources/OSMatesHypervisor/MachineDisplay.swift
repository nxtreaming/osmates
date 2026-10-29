import CoreGraphics
import Foundation
import ImageIO
import OSMatesDomain
import Synchronization
import UniformTypeIdentifiers
import os

// A framebuffer an OS driver presents to, beside the ramfb.
protocol PresentedDisplay: AnyObject, Sendable {
    // Nil while nothing is set up to be shown.
    func image() -> CGImage?
    var size: (width: Int, height: Int)? { get }
    // Whether the guest drew on the scanout since its driver set it up.
    var isDrawn: Bool { get }
    // The size when the guest drew on the scanout, read in one look: a new scanout can come between two.
    var drawnSize: (width: Int, height: Int)? { get }
    // Counts the driver's presents and cursor moves.
    var frameCount: Int { get }
}

extension VirtioGPU: PresentedDisplay {}

// What a machine's window and screenshots show. A machine has two framebuffers, as on QEMU's virt machine: the ramfb
// that the firmware, Windows' boot manager and Windows without a display driver draw on, and the virtio GPU's
// scanout that an OS driver presents to (ADR-0030). The one shown is the one whose guest software last set it up or
// presented to it; and the ramfb again when its contents change while the GPU's driver has presented nothing for a
// second, as when Windows stops with an error. While the driver replaces the scanout, for a new mode, until the guest
// draws on the new one, the GPU's last frame stays for up to a second (ADR-0044).
final class MachineDisplay: Sendable {
    let ramfb: Ramfb
    private let now: @Sendable () -> ContinuousClock.Instant
    private let state: Mutex<State>
    // A frame the view has not drawn yet, which wakes it once (FX-07).
    private let woken = Atomic(false)
    private let wake = Mutex<Callback?>(nil)

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")

    private struct State {
        // The GPU joins when the machine starts, which wires its interrupts.
        var gpu: (any PresentedDisplay)?
        var sizeChanged: (@Sendable (_ width: Int, _ height: Int) -> Void)?
        var showsGPU = false
        var presented: ContinuousClock.Instant?
        // When the heuristic last looked at the ramfb, and its changes then.
        var sampled: (time: ContinuousClock.Instant, changes: UInt64)?
        // The ramfb's pixels, which no driver announces changes to, as last compared.
        var ramfbFrame = FrameChange()
        var compared: ContinuousClock.Instant?
        var ramfbChanges: UInt64 = 0
        // The GPU's last drawn frame and size, and since when its scanout is gone or not drawn on.
        var lastImage: CGImage?
        var lastSize: (width: Int, height: Int)?
        var lostScanout: ContinuousClock.Instant?
        var reportedSize: (width: Int, height: Int)?
        // Guest pixels per point of the window.
        var scale: Int
    }

    // How often the ramfb is sampled while the GPU is shown, and how long the GPU must have been quiet.
    static let sampleInterval = Duration.milliseconds(500)
    static let quietInterval = Duration.seconds(1)
    // How often the ramfb's pixels are compared at most, and waits look at the frame count.
    static let frameInterval = Duration.milliseconds(10)

    init(ramfb: Ramfb, scale: Int = 1, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.ramfb = ramfb
        self.now = now
        state = Mutex(State(scale: scale))
        ramfb.onConfigure { [weak self] in self?.state.withLock { $0.showsGPU = false } }
    }

    // `sizeChanged` gets each size of the engine's display rule the GPU's scanout takes, once.
    func attach(
        _ gpu: any PresentedDisplay, sizeChanged: (@Sendable (_ width: Int, _ height: Int) -> Void)? = nil
    ) {
        state.withLock { state in
            state.gpu = gpu
            state.sizeChanged = sizeChanged
        }
    }

    var scale: Int {
        get { state.withLock { $0.scale } }
        set { state.withLock { $0.scale = newValue } }
    }

    // MARK: - Saved state (ADR-0064)

    // Which framebuffer it shows, the ramfb's mode and the scale: the saved display wins over the machine's
    // configuration, which follows it.
    struct SavedState: Codable, Equatable, Sendable {
        var showsGPU: Bool
        var scale: Int
        var ramfb: Ramfb.Mode?
    }

    var saved: SavedState {
        let (showsGPU, scale) = state.withLock { ($0.showsGPU, $0.scale) }
        return SavedState(showsGPU: showsGPU, scale: scale, ramfb: ramfb.mode)
    }

    func restore(_ saved: SavedState) throws {
        guard DisplaySpec.scales.contains(saved.scale) else {
            throw DeviceState.invalid("the display", "has a scale of \(saved.scale)")
        }
        try ramfb.restore(saved.ramfb)
        state.withLock { state in
            state.showsGPU = saved.showsGPU
            state.scale = saved.scale
            state.presented = saved.showsGPU ? now() : nil
        }
    }

    // A restored GPU's scanout, as the size it shows, once; the runner records it as it does a mode the guest sets.
    // Which framebuffer is shown stays as restored.
    func announceRestoredScanout() {
        guard let gpu = state.withLock({ $0.gpu }), let size = gpu.drawnSize ?? gpu.size else { return }
        takeSize(width: size.width, height: size.height, isDrawn: gpu.isDrawn)
    }

    // `handler` runs once per wake, on the GPU's thread, for each new frame or cursor move after the view took the last.
    func onChange(_ handler: (@Sendable () -> Void)?) {
        wake.withLock { $0 = handler.map(Callback.init) }
    }

    func changed() {
        guard !woken.exchange(true, ordering: .acquiringAndReleasing) else { return }
        wake.withLock { $0 }?.run()
    }

    // Whether a frame came since the last call.
    func takeWake() -> Bool {
        woken.exchange(false, ordering: .acquiringAndReleasing)
    }

    // The GPU's driver set a scanout of this size or flushed to it. The size is shown once the guest drew on it, or at
    // once when the GPU has shown nothing before.
    func gpuPresented(width: Int, height: Int, isDrawn: Bool) {
        let time = now()
        takeSize(width: width, height: height, isDrawn: isDrawn) { state in
            state.showsGPU = true
            state.presented = time
        }
    }

    // `change` goes in the same hold as the size.
    private func takeSize(width: Int, height: Int, isDrawn: Bool, along change: (inout State) -> Void = { _ in }) {
        let (handler, isNew) = state.withLock { state -> ((@Sendable (Int, Int) -> Void)?, Bool) in
            change(&state)
            guard isDrawn || state.lastSize == nil else { return (nil, false) }
            state.lastSize = (width, height)
            state.lostScanout = nil
            let isNew = state.reportedSize.map { $0 != (width, height) } ?? true
            state.reportedSize = (width, height)
            return (state.sizeChanged, isNew)
        }
        guard isNew else { return }
        guard DisplaySpec.limits(engine: .hypervisor, system: nil).contains(width: width, height: height) else {
            Self.logger.fault("The guest's display driver shows \(width) x \(height), outside the display rule")
            return
        }
        handler?(width, height)
    }

    // The GPU, when it is the one to show.
    private func shown() -> (gpu: (any PresentedDisplay)?, showsGPU: Bool) {
        let time = now()
        return state.withLock { state in
            if state.showsGPU, state.sampled.map({ time - $0.time >= Self.sampleInterval }) ?? true {
                compareRamfb(&state, at: time)
                let quiet = state.presented.map { time - $0 >= Self.quietInterval } ?? true
                if let sampled = state.sampled, sampled.changes != state.ramfbChanges, quiet {
                    state.showsGPU = false
                }
                state.sampled = (time, state.ramfbChanges)
            }
            return (state.gpu, state.showsGPU)
        }
    }

    private func compareRamfb(_ state: inout State, at time: ContinuousClock.Instant) {
        guard state.compared.map({ time - $0 >= Self.frameInterval }) ?? true else { return }
        state.compared = time
        if ramfb.withPixels({ state.ramfbFrame.update($0) }) == true {
            state.ramfbChanges += 1
        }
    }

    // Whether the GPU's last drawn frame stands in for a scanout the driver is replacing.
    private func keepsLastFrame(_ state: inout State) -> Bool {
        let time = now()
        let since = state.lostScanout ?? time
        state.lostScanout = since
        return time - since < Self.quietInterval
    }

    func image() -> CGImage? {
        let (gpu, showsGPU) = shown()
        guard showsGPU else { return ramfb.image() ?? gpu?.image() }
        if gpu?.isDrawn == true, let image = gpu?.image() {
            state.withLock { state in
                state.lastImage = image
                state.lostScanout = nil
            }
            return image
        }
        let kept = state.withLock { state in keepsLastFrame(&state) ? state.lastImage : nil }
        return kept ?? gpu?.image() ?? ramfb.image()
    }

    // The size of what it shows, in the guest's pixels.
    var size: (width: Int, height: Int)? {
        shownFramebuffer.map { ($0.width, $0.height) }
    }

    // The size a recording's video keeps: the guest's mode while its GPU's scanout shows, within the engine's sizes;
    // while the firmware's ramfb or nothing shows, the machine's display, which the desktop comes back to (ADR-0101
    // point 13).
    func videoSize(of spec: DisplaySpec) -> (width: Int, height: Int) {
        guard let shown = shownFramebuffer, shown.isGPU else { return (spec.width, spec.height) }
        let limits = DisplaySpec.limits(engine: .hypervisor, system: nil)
        return (min(shown.width, limits.widths.upperBound), min(shown.height, limits.heights.upperBound))
    }

    // The size of what it shows, and whether that is the GPU's scanout.
    var shownFramebuffer: (width: Int, height: Int, isGPU: Bool)? {
        let (gpu, showsGPU) = shown()
        let ramfbSize = ramfb.mode.map { (width: $0.width, height: $0.height, isGPU: false) }
        guard showsGPU else {
            return ramfbSize ?? gpu?.size.map { (width: $0.width, height: $0.height, isGPU: true) }
        }
        if let size = gpu?.drawnSize {
            return (size.width, size.height, true)
        }
        let kept = state.withLock { state in keepsLastFrame(&state) ? state.lastSize : nil }
        return (kept ?? gpu?.size).map { (width: $0.width, height: $0.height, isGPU: true) } ?? ramfbSize
    }

    // Every change to what the display shows: the GPU's frames and its cursor's moves, and changes to the ramfb's
    // pixels.
    var frame: UInt64 {
        let time = now()
        let (gpu, ramfbChanges) = state.withLock { state in
            compareRamfb(&state, at: time)
            return (state.gpu, state.ramfbChanges)
        }
        return UInt64(gpu?.frameCount ?? 0) + ramfbChanges
    }

    // Returns the frame once the condition holds or the time is up, and whether it held.
    func wait(for condition: DisplayCondition, timeout: Duration) async throws -> (frame: UInt64, isSatisfied: Bool) {
        let deadline = ContinuousClock.now + timeout
        var last = frame
        var changed = ContinuousClock.now
        while true {
            let current = frame
            let time = ContinuousClock.now
            if current != last {
                last = current
                changed = time
            }
            switch condition {
            case .changed(let since) where current > since:
                return (current, true)
            case .stable(let quiet) where time - changed >= quiet:
                return (current, true)
            default:
                break
            }
            if time >= deadline {
                return (current, false)
            }
            try await Task.sleep(for: Self.frameInterval)
        }
    }

    // With a size, the image scaled down to at most that many pixels on its long side, for a thumbnail (ADR-0047).
    func png(maxPixelSize: Int? = nil) -> (data: Data, width: Int, height: Int)? {
        guard let shown = image(), let image = maxPixelSize.map({ Self.scaled(shown, to: $0) }) ?? shown else {
            return nil
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (data as Data, image.width, image.height)
    }

    static func scaled(_ image: CGImage, to maxPixelSize: Int) -> CGImage? {
        let (width, height) = MachineThumbnail.fitted(
            width: image.width, height: image.height, maxPixelSize: maxPixelSize)
        guard width != image.width || height != image.height else { return image }
        guard
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}
