import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import UniformTypeIdentifiers

// A framebuffer an OS driver presents to, beside the ramfb.
protocol PresentedDisplay: AnyObject, Sendable {
    // Nil while nothing is set up to be shown.
    func image() -> CGImage?
    var size: (width: Int, height: Int)? { get }
}

extension VirtioGPU: PresentedDisplay {}

// What a machine's window and screenshots show. A machine has two framebuffers, as on QEMU's virt machine: the ramfb
// that the firmware, Windows' boot manager and Windows without a display driver draw on, and the virtio GPU's
// scanout that an OS driver presents to (ADR-0030). The one shown is the one whose guest software last set it up or
// presented to it; and the ramfb again when its contents change while the GPU's driver has presented nothing for a
// second, as when Windows stops with an error.
final class MachineDisplay: Sendable {
    let ramfb: Ramfb
    private let now: @Sendable () -> ContinuousClock.Instant
    private let state = Mutex(State())

    private struct State {
        // The GPU joins when the machine starts, which wires its interrupts.
        var gpu: (any PresentedDisplay)?
        var showsGPU = false
        var presented: ContinuousClock.Instant?
        var sampled: ContinuousClock.Instant?
        var signature: UInt64?
    }

    // How often the ramfb is sampled while the GPU is shown, and how long the GPU must have been quiet.
    static let sampleInterval = Duration.milliseconds(500)
    static let quietInterval = Duration.seconds(1)

    init(ramfb: Ramfb, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.ramfb = ramfb
        self.now = now
        ramfb.onConfigure { [weak self] in self?.state.withLock { $0.showsGPU = false } }
    }

    func attach(_ gpu: any PresentedDisplay) {
        state.withLock { $0.gpu = gpu }
    }

    // The GPU's driver set a scanout or flushed to it.
    func gpuPresented() {
        let time = now()
        state.withLock {
            $0.showsGPU = true
            $0.presented = time
        }
    }

    // The GPU, when it is the one to show.
    private func shown() -> (gpu: (any PresentedDisplay)?, showsGPU: Bool) {
        let time = now()
        return state.withLock { state in
            if state.showsGPU, state.sampled.map({ time - $0 >= Self.sampleInterval }) ?? true {
                let signature = ramfb.signature()
                let quiet = state.presented.map { time - $0 >= Self.quietInterval } ?? true
                if let previous = state.signature, let signature, signature != previous, quiet {
                    state.showsGPU = false
                }
                state.signature = signature
                state.sampled = time
            }
            return (state.gpu, state.showsGPU)
        }
    }

    func image() -> CGImage? {
        let (gpu, showsGPU) = shown()
        return showsGPU ? gpu?.image() ?? ramfb.image() : ramfb.image() ?? gpu?.image()
    }

    // The size of what it shows, in the guest's pixels.
    var size: (width: Int, height: Int)? {
        let (gpu, showsGPU) = shown()
        let ramfbSize = ramfb.mode.map { (width: $0.width, height: $0.height) }
        return showsGPU ? gpu?.size ?? ramfbSize : ramfbSize ?? gpu?.size
    }

    func png() -> (data: Data, width: Int, height: Int)? {
        guard let image = image() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (data as Data, image.width, image.height)
    }
}
