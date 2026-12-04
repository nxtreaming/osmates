import AppKit
import Metal
import QuartzCore
import os

// One present at a time, at a refresh after a change; one the GPU has not finished in `staleAfter` holds none.
struct PresentPacer {
    struct Shown: Equatable {
        var generation: UInt64
        var width: Int
        var height: Int
        // Whether the frame draws the guest's cursor in.
        var cursor = true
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
public enum ScanoutLayout {
    public static func drawableSize(of size: CGSize, scale: CGFloat) -> CGSize {
        let scale = scale > 0 ? scale : 1
        return CGSize(
            width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
    }
}

// The drawable presents on the event the GPU signals once the renderer drew into it; nothing is read back. Whoever
// owns the layer ticks it: at every refresh of the screen, or at a pace of its own.
@MainActor
public final class ScanoutPresenter: NSObject {
    public let layer: any ScanoutLayer
    private let source: any ScanoutSource
    private let event: (any MTLSharedEvent)?
    private let listener = MTLSharedEventListener(
        dispatchQueue: DispatchQueue(label: "com.osmates.scanout.present", qos: .userInteractive))
    private(set) var pacer = PresentPacer()
    // What the layer was last set to; the layer starts as `standard` has it.
    public private(set) var presentation = ScanoutPresentation.standard
    // A window that is not on screen draws nothing; its layer keeps the last frame until it is again.
    public var isVisible: @MainActor () -> Bool = { true }
    // Whether frames draw the guest's cursor in: not while the Mac's pointer wears it over the window (ADR-0226).
    public var drawsCursor = true
    public private(set) var presented = 0

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "gpu")

    public init(source: any ScanoutSource, layer: any ScanoutLayer) {
        self.source = source
        self.layer = layer
        event = source.metalDevice?.makeSharedEvent()
        super.init()
        if event == nil {
            Self.logger.error("The GPU has no Metal device to present the display with")
        }
    }

    @objc public func step(_ link: CADisplayLink) {
        tick()
    }

    public func tick(at now: ContinuousClock.Instant = .now) {
        guard let event, let wanted else { return }
        guard let number = pacer.next(wanted, at: now) else { return }
        let presentation = source.presentation
        if presentation != self.presentation {
            layer.show(presentation)
            self.presentation = presentation
        }
        guard let drawable = layer.nextScanoutDrawable() else {
            pacer.missed(number)
            return
        }
        let held = HeldDrawable(drawable: drawable, event: event, listener: listener)
        source.present(into: drawable.texture, signal: event, value: number, cursor: wanted.cursor) {
            [weak self] drew in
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

    // A frame waits for a tick, or one is on its way to the screen: an owner whose refreshes pause keeps them going.
    public var isPresenting: Bool {
        guard let wanted else { return false }
        return pacer.inFlight != nil || pacer.shown != wanted
    }

    private var wanted: PresentPacer.Shown? {
        let size = layer.drawableSize
        guard event != nil, size.width >= 1, size.height >= 1, isVisible() else { return nil }
        return PresentPacer.Shown(
            generation: source.generation, width: Int(size.width), height: Int(size.height), cursor: drawsCursor)
    }

    private func finishedPresent(_ number: UInt64) {
        presented += 1
        pacer.finished(number)
    }
}

// A drawable on its way to the GPU's thread and the event's queue, which present it once.
private struct HeldDrawable: @unchecked Sendable {
    let drawable: any ScanoutDrawable
    let event: any MTLSharedEvent
    let listener: MTLSharedEventListener
}
