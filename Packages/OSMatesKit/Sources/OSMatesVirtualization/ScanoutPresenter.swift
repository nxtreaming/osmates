import AppKit
import Metal
import OSMatesGPU
import QuartzCore
import os

// One present at a time, at a refresh after a change; one the GPU has not finished in `staleAfter` holds none.
struct PresentPacer {
    struct Shown: Equatable {
        var generation: UInt64
        var width: Int
        var height: Int
    }

    static let staleAfter = Duration.seconds(1)

    private(set) var shown: Shown?
    private(set) var inFlight: (number: UInt64, since: ContinuousClock.Instant)?
    private var count: UInt64 = 0

    // The number of the present to make now, which is also the value its event is signalled with; nil to wait.
    mutating func next(_ wanted: Shown, at now: ContinuousClock.Instant) -> UInt64? {
        if let inFlight, now - inFlight.since < Self.staleAfter { return nil }
        guard wanted != shown else { return nil }
        count += 1
        inFlight = (count, now)
        shown = wanted
        return count
    }

    // Whether it reached the screen or not: a present that failed is not made again until something changes.
    mutating func finished(_ number: UInt64) {
        if inFlight?.number == number {
            inFlight = nil
        }
    }

    // No drawable came: the same frame is due at the next refresh.
    mutating func missed(_ number: UInt64) {
        guard inFlight?.number == number else { return }
        inFlight = nil
        shown = nil
    }
}

// Whole pixels, at least one.
enum ScanoutLayout {
    static func drawableSize(of size: CGSize, scale: CGFloat) -> CGSize {
        let scale = scale > 0 ? scale : 1
        return CGSize(
            width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
    }
}

// The drawable presents on the event the GPU signals once the renderer drew into it; nothing is read back.
@MainActor
final class ScanoutPresenter: NSObject {
    let layer: CAMetalLayer
    private let gpu: VirglGPU
    private let event: (any MTLSharedEvent)?
    private let listener = MTLSharedEventListener(
        dispatchQueue: DispatchQueue(label: "com.osmates.virtualization.present", qos: .userInteractive))
    private(set) var pacer = PresentPacer()
    // A window that is not on screen draws nothing; its layer keeps the last frame until it is again.
    var isVisible: @MainActor () -> Bool = { true }
    private(set) var presented = 0

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "gpu")

    init(gpu: VirglGPU, layer: CAMetalLayer = CAMetalLayer()) {
        self.gpu = gpu
        self.layer = layer
        layer.device = gpu.metalDevice
        layer.pixelFormat = .bgra8Unorm
        // The renderer draws into the texture through OpenGL ES, which may blit as well as render.
        layer.framebufferOnly = false
        layer.isOpaque = true
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.backgroundColor = NSColor.black.cgColor
        layer.allowsNextDrawableTimeout = true
        event = gpu.metalDevice?.makeSharedEvent()
        super.init()
        if event == nil {
            Self.logger.error("The GPU has no Metal device to present the display with")
        }
    }

    @objc func step(_ link: CADisplayLink) {
        tick()
    }

    func tick(at now: ContinuousClock.Instant = .now) {
        let size = layer.drawableSize
        guard let event, size.width >= 1, size.height >= 1, isVisible() else { return }
        let wanted = PresentPacer.Shown(generation: gpu.generation, width: Int(size.width), height: Int(size.height))
        guard let number = pacer.next(wanted, at: now) else { return }
        guard let drawable = layer.nextDrawable() else {
            pacer.missed(number)
            return
        }
        let held = HeldDrawable(drawable: drawable, event: event, listener: listener)
        gpu.present(into: drawable.texture, signal: event, value: number) { [weak self] drew in
            guard drew else {
                Task { @MainActor in self?.pacer.finished(number) }
                return
            }
            held.event.notify(held.listener, atValue: number) { _, _ in
                held.drawable.present()
                Task { @MainActor in self?.finishedPresent(number) }
            }
        }
    }

    private func finishedPresent(_ number: UInt64) {
        presented += 1
        pacer.finished(number)
    }
}

// A drawable on its way to the GPU's thread and the event's queue, which present it once.
private struct HeldDrawable: @unchecked Sendable {
    let drawable: any CAMetalDrawable
    let event: any MTLSharedEvent
    let listener: MTLSharedEventListener
}
