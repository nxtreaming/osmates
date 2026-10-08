import CoreGraphics
import Foundation
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesHypervisor

// The machine shows the framebuffer its guest draws on: the ramfb or the GPU's scanout.
@Suite struct MachineDisplayTests {
    let memory: GuestMemory
    let ramfb: Ramfb
    let display: MachineDisplay
    let gpu = Scanout()
    let clock = Clock()

    final class Clock: Sendable {
        let time = Mutex(ContinuousClock.now)
        func advance(by duration: Duration) { time.withLock { $0 += duration } }
    }

    // A scanout of 1920 by 1200, once something is set up on it.
    final class Scanout: PresentedDisplay {
        let enabled = Mutex(false)

        func image() -> CGImage? {
            guard enabled.withLock({ $0 }) else { return nil }
            return CGContext(
                data: nil, width: 1920, height: 1200, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)?
                .makeImage()
        }

        var size: (width: Int, height: Int)? { enabled.withLock { $0 } ? (1920, 1200) : nil }

        let frames = Mutex(0)
        var frameCount: Int { frames.withLock { $0 } }
    }

    init() {
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 4096)
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: 1 << 20)
        memory = GuestMemory(base: 0x4000_0000, size: 1 << 20, pointer: pointer)
        ramfb = Ramfb(memory: memory)
        let clock = clock
        display = MachineDisplay(ramfb: ramfb) { clock.time.withLock { $0 } }
        display.attach(gpu)
    }

    // The firmware sets a mode of 64 by 32 on the ramfb.
    func setRamfbMode() {
        var configuration = Data()
        for field: UInt32 in [0, 0x4000_1000, 0x3432_5258, 0, 64, 32, 256] {
            configuration.append(contentsOf: field.bigEndianBytes)
        }
        ramfb.configure(configuration)
    }

    func present() {
        gpu.enabled.withLock { $0 = true }
        gpu.frames.withLock { $0 += 1 }
        display.gpuPresented()
    }

    @Test func showsTheRamfbUntilADriverPresentsToTheGPU() {
        #expect(display.image() == nil && display.size == nil)
        setRamfbMode()
        #expect(display.size?.width == 64 && display.image()?.height == 32)
        present()
        #expect(display.size?.width == 1920 && display.image()?.height == 1200)
    }

    // Windows' boot manager sets a mode on the ramfb while the firmware's last frame is still on the GPU.
    @Test func goesBackToTheRamfbWhenAModeIsSetOnIt() {
        setRamfbMode()
        present()
        setRamfbMode()
        #expect(display.size?.width == 64)
        present()
        #expect(display.size?.width == 1920)
        // A reset, or a driver that lets the scanout go, leaves the ramfb.
        gpu.enabled.withLock { $0 = false }
        #expect(display.size?.width == 64 && display.image()?.width == 64)
    }

    // Windows draws its stop error on the ramfb, whatever the GPU's driver last showed.
    @Test func goesBackToTheRamfbWhenItChangesWhileTheGPUIsQuiet() {
        setRamfbMode()
        present()
        #expect(display.size?.width == 1920)
        // The ramfb changes while the GPU still presents: both are drawn on, and the GPU stays.
        memory.write(Data(repeating: 0xFF, count: 4096), at: 0x4000_1000)
        clock.advance(by: .milliseconds(600))
        #expect(display.size?.width == 1920)
        // It stays without changes, however long the GPU is quiet.
        clock.advance(by: .seconds(60))
        #expect(display.size?.width == 1920)
        memory.write(Data(repeating: 0x55, count: 4096), at: 0x4000_1000)
        #expect(display.size?.width == 1920, "the ramfb is sampled twice a second")
        clock.advance(by: .milliseconds(600))
        #expect(display.size?.width == 64)
        present()
        #expect(display.size?.width == 1920)
    }

    // Frames count the GPU's presents and every change to the ramfb's pixels, and waits watch them.
    @Test func countsFramesOfBothFramebuffers() async throws {
        setRamfbMode()
        let first = display.frame
        #expect(display.frame == first, "nothing changed")
        memory.write(Data(repeating: 0x77, count: 4096), at: 0x4000_1000)
        clock.advance(by: .milliseconds(20))
        #expect(display.frame == first + 1)
        present()
        #expect(display.frame == first + 2)

        let unchanged = try await display.wait(for: .changed(since: display.frame), timeout: .milliseconds(50))
        #expect(!unchanged.isSatisfied)
        let stable = try await display.wait(for: .stable(quiet: .milliseconds(30)), timeout: .seconds(2))
        #expect(stable.isSatisfied && stable.frame == first + 2)
    }
}
