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
    let sizes = Sizes()
    static let epoch = DisplayEpoch(rawValue: 0x10)

    final class Sizes: Sendable {
        let reported = Mutex<[String]>([])
    }

    final class Clock: Sendable {
        let time = Mutex(ContinuousClock.now)
        func advance(by duration: Duration) { time.withLock { $0 += duration } }
    }

    // A scanout of 1920 by 1200 unless the guest sets another size, once something is set up on it. A broken one shows
    // a rectangle past its resource: it has a size and no image.
    final class Scanout: PresentedDisplay {
        let enabled = Mutex(false)
        let drawn = Mutex(true)
        let broken = Mutex(false)
        let shape = Mutex((width: 1920, height: 1200))

        // How many images it made.
        let images = Mutex(0)

        func image() -> CGImage? {
            images.withLock { $0 += 1 }
            guard enabled.withLock({ $0 }), !broken.withLock({ $0 }) else { return nil }
            let (width, height) = shape.withLock { $0 }
            return CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)?
                .makeImage()
        }

        // Runs after the display's next look at the scanout, as a command of the driver's landing then.
        let afterNextLook = Mutex<(@Sendable () -> Void)?>(nil)

        private func looked() {
            afterNextLook.withLock { look in
                defer { look = nil }
                return look
            }?()
        }

        var size: (width: Int, height: Int)? {
            defer { looked() }
            return enabled.withLock { $0 } ? shape.withLock { $0 } : nil
        }

        var isDrawn: Bool {
            defer { looked() }
            return enabled.withLock { $0 } && drawn.withLock { $0 }
        }

        var drawnSize: (width: Int, height: Int)? {
            defer { looked() }
            return enabled.withLock { $0 } && drawn.withLock { $0 } ? shape.withLock { $0 } : nil
        }

        let frames = Mutex(0)
        var frameCount: Int { frames.withLock { $0 } }
    }

    init() {
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 4096)
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: 1 << 20)
        memory = GuestMemory(base: 0x4000_0000, size: 1 << 20, pointer: pointer)
        ramfb = Ramfb(memory: memory)
        let clock = clock
        display = MachineDisplay(ramfb: ramfb, epoch: Self.epoch) { clock.time.withLock { $0 } }
        let sizes = sizes
        display.attach(gpu) { width, height in sizes.reported.withLock { $0.append("\(width)x\(height)") } }
    }

    // The firmware sets a mode of 64 by 32 on the ramfb.
    func setRamfbMode() {
        var configuration = Data()
        for field: UInt32 in [0, 0x4000_1000, 0x3432_5258, 0, 64, 32, 256] {
            configuration.append(contentsOf: field.bigEndianBytes)
        }
        ramfb.configure(configuration)
    }

    func present(width: Int = 1920, height: Int = 1200, isDrawn: Bool = true) {
        gpu.shape.withLock { $0 = (width, height) }
        gpu.enabled.withLock { $0 = true }
        gpu.drawn.withLock { $0 = isDrawn }
        gpu.frames.withLock { $0 += 1 }
        display.gpuPresented(width: width, height: height, isDrawn: isDrawn)
    }

    @Test func showsTheRamfbUntilADriverPresentsToTheGPU() {
        #expect(display.image() == nil && display.size == nil)
        setRamfbMode()
        #expect(display.size?.width == 64 && display.image()?.height == 32)
        present()
        #expect(display.size?.width == 1920 && display.image()?.height == 1200)
    }

    // A recording's video keeps the machine's display while the firmware's ramfb or nothing shows, as Windows Boot
    // Manager's 1024 by 768, and the guest's mode within the engine's sizes once its GPU shows (ADR-0101 point 13).
    @Test func sizesAVideoByWhatShows() {
        let spec = DisplaySpec(width: 1920, height: 1080)
        var size = display.videoSize(of: spec)
        #expect(size.width == 1920 && size.height == 1080, "nothing shows")
        setRamfbMode()
        size = display.videoSize(of: spec)
        #expect(size.width == 1920 && size.height == 1080, "the ramfb's 64 by 32")
        present(width: 1280, height: 800)
        size = display.videoSize(of: spec)
        #expect(size.width == 1280 && size.height == 800)
        present(width: 5120, height: 2880)
        size = display.videoSize(of: spec)
        #expect(size.width == 5120 && size.height == 2880, "Windows' 5K display (ADR-0206)")
        present(width: 8192, height: 8320)
        size = display.videoSize(of: spec)
        #expect(size.width == 4096 && size.height == 4096, "8184 a side, then 16,777,216 pixels")
        present(width: 8184, height: 4600)
        size = display.videoSize(of: spec)
        #expect(size.width == 5462 && size.height == 3070)
    }

    // ADR-0064: a restored scanout's size goes to the runner once, and the framebuffer shown stays the restored one.
    @Test func announcesARestoredScanoutWithoutShowingIt() throws {
        setRamfbMode()
        gpu.shape.withLock { $0 = (2880, 1800) }
        gpu.enabled.withLock { $0 = true }
        try display.restore(MachineDisplay.SavedState(showsGPU: false, scale: 2, ramfb: ramfb.mode))
        display.announceRestoredScanout()
        display.announceRestoredScanout()
        #expect(sizes.reported.withLock { $0 } == ["2880x1800"])
        #expect(display.size?.width == 64, "the ramfb, as saved")
    }

    // Windows' boot manager sets a mode on the ramfb while the firmware's last frame is still on the GPU.
    @Test func goesBackToTheRamfbWhenAModeIsSetOnIt() {
        setRamfbMode()
        present()
        setRamfbMode()
        #expect(display.size?.width == 64)
        present()
        #expect(display.size?.width == 1920)
        // A reset, or a driver that lets the scanout go for more than a second, leaves the ramfb.
        gpu.enabled.withLock { $0 = false }
        #expect(display.size?.width == 1920)
        clock.advance(by: .seconds(1))
        #expect(display.size?.width == 64 && display.image()?.width == 64)
    }

    // viogpudo destroys the scanout's framebuffer before it makes the one of the new mode (ADR-0044).
    @Test func keepsTheLastGPUFrameWhileTheScanoutIsReplaced() throws {
        setRamfbMode()
        present()
        #expect(display.image()?.width == 1920)
        gpu.enabled.withLock { $0 = false }
        clock.advance(by: .milliseconds(300))
        #expect(display.image()?.width == 1920 && display.size?.width == 1920, "not the firmware's frame")
        present(width: 1600, height: 1000)
        #expect(display.image()?.width == 1600 && display.size?.height == 1000)
    }

    // Windows shows black while it changes the mode: screenshots, the size and its report keep the last drawn frame
    // until the guest draws on the new scanout, for up to a second.
    @Test func keepsTheLastGPUFrameUntilTheGuestDrawsOnANewScanout() throws {
        setRamfbMode()
        present()
        #expect(display.image()?.width == 1920)

        present(width: 1600, height: 1000, isDrawn: false)
        #expect(display.image()?.width == 1920 && display.size?.width == 1920, "not the empty framebuffer")
        #expect(sizes.reported.withLock { $0 } == ["1920x1200"])
        present(width: 1600, height: 1000)
        #expect(display.image()?.width == 1600 && display.size?.height == 1000)
        #expect(sizes.reported.withLock { $0 } == ["1920x1200", "1600x1000"])

        present(width: 1280, height: 800, isDrawn: false)
        #expect(display.size?.width == 1600)
        clock.advance(by: .seconds(1))
        #expect(display.size?.width == 1280 && display.image()?.width == 1280, "the GPU's, not the firmware's")
    }

    // The engine forgets the pointer when the guest draws on a new scanout, so a size it shows before is not one.
    @Test func showsASizeOnlyOnceTheGuestDrewOnIt() {
        setRamfbMode()
        present()
        let gpu = gpu
        gpu.afterNextLook.withLock {
            $0 = {
                gpu.shape.withLock { $0 = (1600, 1000) }
                gpu.drawn.withLock { $0 = false }
            }
        }
        #expect(display.size?.width == 1920)
    }

    // The firmware's first scanout has no frame before it to keep.
    @Test func showsAFirstScanoutAtOnce() {
        setRamfbMode()
        present(isDrawn: false)
        #expect(display.size?.width == 1920 && display.image()?.width == 1920)
        #expect(sizes.reported.withLock { $0 } == ["1920x1200"])
    }

    @Test func reportsAGPUSizeChangeOnce() {
        present()
        present()
        present(width: 1600, height: 1000)
        present(width: 1600, height: 1000)
        #expect(sizes.reported.withLock { $0 } == ["1920x1200", "1600x1000"])
    }

    @Test func ramfbModeSetsDoNotCountAsGPUSizes() {
        setRamfbMode()
        present()
        setRamfbMode()
        #expect(display.size?.width == 64)
        #expect(sizes.reported.withLock { $0 } == ["1920x1200"])
    }

    // A guest can show any rectangle of a resource; the engine takes every system's displays, 640 to 8184 a side in
    // widths of 8 and 16,777,216 pixels at most, and the runner holds a size to the machine's own rule.
    @Test func ignoresGuestSizesOutsideTheEngineRule() {
        present(width: 8192, height: 8192)
        present(width: 1, height: 1)
        present(width: 1601, height: 1000)
        present(width: 4104, height: 4096)
        present(width: 5120, height: 2880)
        present(width: 1600, height: 1000)
        #expect(sizes.reported.withLock { $0 } == ["5120x2880", "1600x1000"])
        #expect(display.size?.width == 1600, "it still shows what the guest presents")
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

    // Frames count the GPU's presents, every change to the ramfb's pixels and each epoch's start, and waits watch them.
    @Test(.timeLimit(.minutes(1))) func countsFramesOfBothFramebuffers() async throws {
        setRamfbMode()
        let first = display.frame
        #expect(display.frame == first, "nothing changed")
        memory.write(Data(repeating: 0x77, count: 4096), at: 0x4000_1000)
        clock.advance(by: .milliseconds(20))
        #expect(display.frame == FrameID(epoch: first.epoch, number: first.number + 1))
        present()
        let gpu = FrameID(epoch: first.epoch.next(), number: first.number + 3)
        #expect(display.frame == gpu, "a present, and the epoch of the GPU's size")

        let unchanged = try await display.wait(
            for: .changed(since: display.frame), timeout: .milliseconds(50), fallback: (1024, 768))
        #expect(!unchanged.isSatisfied)
        let stable = try await display.wait(
            for: .stable(quiet: .milliseconds(30)), timeout: .seconds(2), fallback: (1024, 768))
        #expect(stable.isSatisfied && stable.shown.frame == gpu)
        let earlier = try await display.wait(
            for: .changed(since: FrameID(epoch: first.epoch, number: gpu.number + 5)), timeout: .seconds(2),
            fallback: (1024, 768))
        #expect(earlier.isSatisfied, "a frame of another epoch is a change")
    }
}

// The display's epoch is one size the window, size reads and screenshots take from one decision (ADR-0108).
extension MachineDisplayTests {
    func current() -> MachineDisplay.Shown {
        display.current(fallback: (1024, 768))
    }

    @Test func aNewSizeStartsAnEpoch() {
        present()
        let first = current()
        #expect(first.frame == FrameID(epoch: Self.epoch, number: 1) && first.width == 1920)
        present()
        #expect(current().frame == FrameID(epoch: Self.epoch, number: 2), "the same size keeps it")
        present(width: 1600, height: 1000)
        #expect(current().frame == FrameID(epoch: Self.epoch.next(), number: 4), "its start is a frame too")
        #expect(current().width == 1600 && !current().isResizing)
    }

    @Test func aReplacedScanoutIsResizingWhileTheLastFrameStands() {
        present()
        _ = current()
        present(width: 1600, height: 1000, isDrawn: false)
        var shown = current()
        #expect(shown.isResizing && shown.width == 1920 && shown.frame.epoch == Self.epoch)
        clock.advance(by: .milliseconds(900))
        #expect(current().isResizing)
        clock.advance(by: .milliseconds(100))
        shown = current()
        #expect(!shown.isResizing && shown.width == 1600 && shown.frame.epoch == Self.epoch.next())

        // Drawn on before the second is out, the new scanout ends it at once.
        present(width: 1600, height: 1000)
        _ = current()
        present(width: 1280, height: 800, isDrawn: false)
        #expect(current().isResizing && current().frame.epoch == Self.epoch.next())
        present(width: 1280, height: 800)
        shown = current()
        #expect(!shown.isResizing && shown.width == 1280 && shown.frame.epoch == Self.epoch.next().next())

        // The same size again, as a driver that sets the mode up anew, is not a resize.
        present(width: 1280, height: 800, isDrawn: false)
        shown = current()
        #expect(!shown.isResizing && shown.width == 1280 && shown.frame.epoch == Self.epoch.next().next())
    }

    @Test func aReadThatShowsTheRamfbStartsAnEpoch() {
        present()
        #expect(current().frame.epoch == Self.epoch)
        setRamfbMode()
        let shown = current()
        #expect(shown.width == 64 && shown.frame.epoch == Self.epoch.next())
    }

    // The firmware's console can show another size between, which nobody may have read (ADR-0108).
    @Test func aGuestRestartStartsAnEpochAtTheSameSize() {
        present()
        #expect(current().frame.epoch == Self.epoch)
        display.guestRestarted()
        let restarted = current()
        #expect(restarted.frame.epoch == Self.epoch.next() && restarted.width == 1920)
        #expect(current().frame.epoch == Self.epoch.next(), "its first read only notes the size")
    }

    // A size the guest showed and left with no read between, as nobody looked at a machine without a window.
    @Test func aSizeThatComesBackBetweenReadsStartsItsEpochs() {
        present()
        let first = current().frame
        present(width: 1600, height: 1000)
        present()
        #expect(current().frame.epoch == first.epoch.next().next())

        setRamfbMode()
        present()
        #expect(current().frame.epoch == first.epoch.next().next().next().next(), "the firmware's console between")
    }

    // No frame of the GPU was kept yet, so a driver's first scanout shows as it is.
    @Test(.timeLimit(.minutes(1))) func aFirstScanoutNotDrawnOnIsCaptured() async throws {
        present(isDrawn: false)

        let shot = try #require(await display.capture())

        #expect(shot.width == 1920 && shot.frame.epoch == Self.epoch)
    }

    @Test func aRestartForgetsTheKeptFrame() throws {
        present()
        let kept = try #require(display.image())
        display.guestRestarted()
        present(isDrawn: false)

        #expect(display.image() !== kept)
        #expect(!current().isResizing)
    }

    @Test(.timeLimit(.minutes(1))) func aScreenshotNamesTheEpochOfItsImage() async throws {
        present()
        let before = current()
        present(width: 1600, height: 1000)

        let shot = try #require(await display.capture())

        #expect(before.frame.epoch == Self.epoch && before.width == 1920)
        #expect(shot.width == 1600 && shot.frame == FrameID(epoch: Self.epoch.next(), number: 3))
    }

    @Test(.timeLimit(.minutes(1))) func aScreenshotWaitsForAResizeToEnd() async throws {
        present()
        _ = current()
        present(width: 1600, height: 1000, isDrawn: false)
        #expect(current().isResizing)

        let capture = Task { await display.capture() }
        try await Task.sleep(for: .milliseconds(100))
        present(width: 1600, height: 1000)
        let shot = try #require(await capture.value)

        #expect(shot.width == 1600 && shot.frame.epoch == Self.epoch.next())
    }

    // A size read and the window's draws decide the same as a capture; only a capture refuses an image of another size.
    @Test(.timeLimit(.minutes(1))) func anImageAndItsSizeComeFromOneDecision() async throws {
        setRamfbMode()
        present()
        let first = current()
        gpu.broken.withLock { $0 = true }

        #expect(display.size?.width == 1920)
        #expect(display.image()?.width == 64, "the window draws the ramfb rather than nothing")
        #expect(await display.capture() == nil)
        #expect(current().frame.epoch == first.frame.epoch && current().width == 1920)
    }

    @Test func eachEpochIsAFrame() {
        present()
        let first = current().frame
        display.guestRestarted()
        #expect(current().frame == FrameID(epoch: first.epoch.next(), number: first.number + 1))
    }
}

// Thumbnails for the library (ADR-0047).
extension MachineDisplayTests {
    @Test func scalesTheShownFrameToAThumbnail() throws {
        present(width: 2880, height: 1800)

        let thumbnail = try #require(display.png(maxPixelSize: 960))
        let full = try #require(display.png())

        #expect(thumbnail.width == 960 && thumbnail.height == 600)
        #expect(full.width == 2880 && full.height == 1800)
    }

    @Test func keepsTheAspectRatio() throws {
        present(width: 1024, height: 2048)
        let tall = try #require(display.png(maxPixelSize: 960))
        #expect(tall.width == 480 && tall.height == 960)
        present(width: 640, height: 480)
        let small = try #require(display.png(maxPixelSize: 960))
        #expect(small.width == 640 && small.height == 480, "a small screen is not scaled up")
    }
}

// The window's view sleeps until something new waits to be drawn.
extension MachineDisplayTests {
    @Test func wakesTheViewOncePerFrameItHasNotTaken() {
        let wakes = Mutex(0)
        display.onChange { wakes.withLock { $0 += 1 } }

        display.changed()
        display.changed()
        #expect(wakes.withLock { $0 } == 1, "a second frame before the view looked wakes nothing")
        #expect(display.takeWake())
        #expect(!display.takeWake())
        display.changed()

        #expect(wakes.withLock { $0 } == 2)
    }

    // Repeated wake callbacks must not grow the GPU queue's stack (ADR-0048).
    @Test func wakesTheViewAtTheSameStackDepthFrameAfterFrame() {
        let depths = Mutex<[Int]>([])
        display.onChange { depths.withLock { $0.append(Thread.callStackReturnAddresses.count) } }

        for _ in 0..<1000 {
            display.changed()
            _ = display.takeWake()
        }

        let taken = depths.withLock { $0 }
        #expect(taken.count == 1000)
        #expect(taken.first == taken.last)
    }

    @Test func wakesNobodyOnceTheViewLeft() {
        let wakes = Mutex(0)
        display.onChange { wakes.withLock { $0 += 1 } }
        display.onChange(nil)

        display.changed()

        #expect(wakes.withLock { $0 } == 0)
    }
}

@Suite struct RedrawScheduleTests {
    @Test func idleWithoutPresents() {
        let schedule = RedrawSchedule(isVisible: true, showsGPU: true, isWoken: false)
        #expect(schedule.link == .paused)
    }

    @Test func wakesOnAPresentOrCursorMove() {
        let schedule = RedrawSchedule(isVisible: true, showsGPU: true, isWoken: true)
        #expect(schedule.link == .everyFrame)
    }

    // The ramfb tells of no change, so it is looked at; the GPU's frames come with a wake.
    @Test func samplesTheRamfbAt30HzWhileShown() {
        let schedule = RedrawSchedule(isVisible: true, showsGPU: false, isWoken: false)
        #expect(schedule.link == .steady(framesPerSecond: 30))
        #expect(schedule.ramfbSampling == nil)
    }

    // ADR-0030's fallback: a ramfb the guest goes back to shows within half a second.
    @Test func samplesTwiceASecondWhileTheGPUIsShown() {
        let schedule = RedrawSchedule(isVisible: true, showsGPU: true, isWoken: false)
        #expect(schedule.ramfbSampling == .milliseconds(500))
    }

    @Test func stopsWhenHidden() {
        for showsGPU in [false, true] {
            let schedule = RedrawSchedule(isVisible: false, showsGPU: showsGPU, isWoken: true)
            #expect(schedule.link == .paused && schedule.ramfbSampling == nil)
        }
    }
}
