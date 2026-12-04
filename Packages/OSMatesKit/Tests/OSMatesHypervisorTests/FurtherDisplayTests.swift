import CoreGraphics
import Foundation
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesHypervisor

// A display after the first has no ramfb: it shows its scanout once the guest sets it up, nothing before, and its
// window follows the sizes it is drawn at (ADR-0188).
@Suite(.timeLimit(.minutes(1))) struct FurtherDisplayTests {
    let gpu = MachineDisplayTests.Scanout()
    let display = MachineDisplay(ramfb: nil, scale: 2)
    let watched = Watched()

    final class Watched: Sendable {
        let sizes = Mutex<[String]>([])
    }

    init() {
        display.attach(gpu)
    }

    func present(width: Int = 1920, height: Int = 1200, isDrawn: Bool = true) {
        gpu.shape.withLock { $0 = (width, height) }
        gpu.enabled.withLock { $0 = true }
        gpu.drawn.withLock { $0 = isDrawn }
        gpu.frames.withLock { $0 += 1 }
        display.gpuPresented(width: width, height: height, isDrawn: isDrawn)
    }

    func watch() {
        let watched = watched
        display.watchSize { width, height in watched.sizes.withLock { $0.append("\(width)x\(height)") } }
    }

    @Test func showsNothingUntilTheGuestSetsItUp() async {
        #expect(display.image() == nil && display.size == nil && display.shownFramebuffer == nil)
        #expect(await display.capture() == nil, "no screenshot of a display the guest has not set up")
        let shown = display.current(fallback: (1920, 1200))
        #expect(shown.width == 1920 && !shown.isGPU, "the machine's size stands in")

        present(width: 1280, height: 800)

        #expect(display.size?.width == 1280 && display.shownFramebuffer?.isGPU == true)
        #expect(display.image()?.width == 1280)
        let capture = await display.capture()
        #expect(capture?.width == 1280 && capture?.height == 800)
    }

    @Test func itsWindowFollowsEachSizeOnce() {
        watch()
        present(width: 1280, height: 800, isDrawn: false)
        present(width: 1280, height: 800)
        present(width: 1600, height: 1000)
        #expect(watched.sizes.withLock { $0 } == ["1280x800", "1600x1000"])
    }

    // X.Org scans a port out of the one root pixmap and flushes only damage, so a port connected again may be set up
    // long before anything is drawn on it; its window opens at the set-up, as at the first connection. A set-up
    // between the disconnection and the guest turning the output off is no first one (ADR-0226).
    @Test func aPortConnectedAgainOpensAtItsSetUp() {
        watch()
        present(width: 1280, height: 800)
        display.setConnected(false)
        present(width: 1280, height: 800, isDrawn: false)
        display.setConnected(true)
        present(width: 1280, height: 800, isDrawn: false)
        #expect(watched.sizes.withLock { $0 } == ["1280x800", "1280x800", "1280x800"])
    }

    // A window made after the guest set the display up opens at the size it has.
    @Test func aLateWatcherHearsTheSizeAtOnce() {
        present(width: 1600, height: 1000)
        watch()
        #expect(watched.sizes.withLock { $0 } == ["1600x1000"])
    }

    @Test func savesWithoutAFirmwareFramebuffer() throws {
        present()
        let saved = display.saved
        #expect(saved.ramfb == nil && saved.showsGPU && saved.scale == 2)
        let restored = MachineDisplay(ramfb: nil)
        try restored.restore(saved)
        #expect(restored.scale == 2)

        let pointer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 4096)
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: 1 << 20)
        let ramfb = Ramfb(memory: GuestMemory(base: 0x4000_0000, size: 1 << 20, pointer: pointer))
        var configuration = Data()
        for field: UInt32 in [0, 0x4000_1000, 0x3432_5258, 0, 64, 32, 256] {
            configuration.append(contentsOf: field.bigEndianBytes)
        }
        ramfb.configure(configuration)
        let first = MachineDisplay(ramfb: ramfb).saved
        #expect(throws: HypervisorError.self, "only the first display has a ramfb") { try restored.restore(first) }
    }
}
