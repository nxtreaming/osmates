import CoreGraphics
import Foundation
import ImageIO
import OSMatesDomain
import Synchronization
import UniformTypeIdentifiers

// A framebuffer an OS driver presents to, beside the ramfb.
protocol PresentedDisplay: AnyObject, Sendable {
    // Nil while nothing is set up to be shown.
    func image() -> CGImage?
    var size: (width: Int, height: Int)? { get }
    // Counts the driver's presents and cursor moves.
    var frameCount: Int { get }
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
        // When the heuristic last looked at the ramfb, and its changes then.
        var sampled: (time: ContinuousClock.Instant, changes: UInt64)?
        // The ramfb's pixels, which no driver announces changes to, as last compared.
        var ramfbFrame = FrameChange()
        var compared: ContinuousClock.Instant?
        var ramfbChanges: UInt64 = 0
    }

    // How often the ramfb is sampled while the GPU is shown, and how long the GPU must have been quiet.
    static let sampleInterval = Duration.milliseconds(500)
    static let quietInterval = Duration.seconds(1)
    // How often the ramfb's pixels are compared at most, and waits look at the frame count.
    static let frameInterval = Duration.milliseconds(10)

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
