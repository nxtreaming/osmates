import CoreGraphics
import OSMatesDomain
import OSMatesGPU
import OSMatesScanout
import Synchronization

// An accelerated GPU's scanout as a display reads it: the size the guest's driver set it up at and whether the guest
// flushed to it since, from the device's changes, and its pixels from the renderer at that size, which are the guest's.
// The window presents it through Metal, as on Virtualization.framework (ADR-0157).
final class AcceleratedScanout: PresentedDisplay {
    let source: any ScanoutSource
    private let state = Mutex(State())

    private struct State {
        var shown: OSMatesGPU.GPUScanout?
        var isDrawn = false
        var frames = 0
        // Changes without the cursor's.
        var pictures = 0
        // The last read, for a look that cannot wait for the renderer.
        var image: CGImage?
    }

    init(source: any ScanoutSource) {
        self.source = source
    }

    // A change the device made; the size the display hears of and whether the guest drew on it, or nil.
    func take(_ change: GPUDisplayChange) -> (width: Int, height: Int, isDrawn: Bool)? {
        state.withLock { state in
            state.frames += 1
            if change != .cursor {
                state.pictures += 1
            }
            switch change {
            case .scanout(let shown?):
                if state.shown?.resource != shown.resource {
                    state.isDrawn = false
                }
                state.shown = shown
            case .scanout(nil):
                state.shown = nil
                state.isDrawn = false
                return nil
            case .flushed:
                guard state.shown != nil else { return nil }
                state.isDrawn = true
            case .cursor:
                return nil
            }
            let isDrawn = state.isDrawn
            return state.shown.map {
                (width: Int($0.rectangle.width), height: Int($0.rectangle.height), isDrawn: isDrawn)
            }
        }
    }

    var scanoutSource: (any ScanoutSource)? { source }

    func image() -> CGImage? {
        state.withLock { $0.shown == nil ? nil : $0.image }
    }

    // The guest sizes the scanout, so a read is at most of the engine's largest display.
    func read() async -> CGImage? {
        let largest = DisplaySpec.engineLargest
        guard let size, size.width <= largest.widths.upperBound, size.height <= largest.heights.upperBound,
            largest.pixels.map({ size.width * size.height <= $0 }) ?? true,
            let image = await source.read(width: size.width, height: size.height)?.image
        else { return nil }
        state.withLock { $0.image = image }
        return image
    }

    // Not kept for `image()`, which stands for the whole scanout.
    func read(maxPixelSize: Int) async -> CGImage? {
        guard let size else { return nil }
        let fitted = MachineThumbnail.fitted(width: size.width, height: size.height, maxPixelSize: maxPixelSize)
        guard fitted != size else { return await read() }
        return await source.read(width: fitted.width, height: fitted.height)?.image
    }

    var size: (width: Int, height: Int)? {
        state.withLock { state in
            state.shown.map { (width: Int($0.rectangle.width), height: Int($0.rectangle.height)) }
        }
    }

    var isDrawn: Bool {
        state.withLock { $0.shown != nil && $0.isDrawn }
    }

    var drawnSize: (width: Int, height: Int)? {
        state.withLock { state in
            guard state.isDrawn, let shown = state.shown else { return nil }
            return (width: Int(shown.rectangle.width), height: Int(shown.rectangle.height))
        }
    }

    var frameCount: Int {
        state.withLock { $0.frames }
    }

    var pictureCount: Int {
        state.withLock { $0.pictures }
    }
}

// An accelerated GPU's scanouts on the machine's displays, by index. As with the 2D GPU, the first display's sizes are
// the machine's (ADR-0188).
final class AcceleratedDisplays: Sendable {
    let scanouts: [AcceleratedScanout]
    private let displays: [MachineDisplay]

    // A source for each display the GPU draws; a display without one stays on what it has.
    init(
        displays: [MachineDisplay], sources: [any ScanoutSource],
        sizeChanged: (@Sendable (_ width: Int, _ height: Int) -> Void)? = nil
    ) {
        let count = min(displays.count, sources.count)
        scanouts = sources.prefix(count).map(AcceleratedScanout.init)
        self.displays = Array(displays.prefix(count))
        for (index, display) in self.displays.enumerated() {
            display.attach(scanouts[index], sizeChanged: index == 0 ? sizeChanged : nil)
        }
    }

    // A change the device made on a scanout, on the renderer's thread.
    func take(_ change: GPUDisplayChange, on scanout: Int) {
        guard scanouts.indices.contains(scanout) else { return }
        if let shown = scanouts[scanout].take(change) {
            displays[scanout].gpuPresented(width: shown.width, height: shown.height, isDrawn: shown.isDrawn)
        }
        displays[scanout].changed()
    }
}
