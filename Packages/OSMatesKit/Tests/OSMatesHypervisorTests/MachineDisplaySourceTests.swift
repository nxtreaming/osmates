import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesHypervisor

// ADR-0114: the engine checks which framebuffer shows without a reader: the GPU at its first drawn frame of a boot, and
// the ramfb only once the GPU drew in the boot and the ramfb showed for `fallbackDelay`.
extension MachineDisplayTests {
    // A change of the ramfb's pixels while the GPU is quiet, seen by the check's own samples.
    func changeTheRamfb(_ byte: UInt8) {
        memory.write(Data(repeating: byte, count: 4096), at: 0x4000_1000)
    }

    @Test func checkReportsTheFirmwareTwoSecondsAfterTheRamfbChangedOnceTheGPUDrew() {
        setRamfbMode()
        present()
        #expect(display.checkSource() == .gpu, "the first drawn frame of a boot")
        #expect(display.checkSource() == nil, "once")
        clock.advance(by: .seconds(2))
        changeTheRamfb(0x55)
        clock.advance(by: .milliseconds(600))
        #expect(display.checkSource() == nil, "the ramfb shows from here")
        clock.advance(by: .seconds(1))
        #expect(display.checkSource() == nil)
        clock.advance(by: .seconds(1))
        #expect(display.checkSource() == .firmware)
        clock.advance(by: .seconds(1))
        #expect(display.checkSource() == nil, "once")
        present()
        #expect(display.checkSource() == .gpu, "drawn again")
        #expect(display.checkSource() == nil)
    }

    @Test func aLostScanoutAfterADrawnFrameReportsTheFirmware() {
        setRamfbMode()
        present()
        gpu.enabled.withLock { $0 = false }
        #expect(display.checkSource() == nil)
        clock.advance(by: MachineDisplay.fallbackDelay)
        #expect(display.checkSource() == .firmware)
    }

    @Test func aResetInsideTheDelayCancelsIt() {
        setRamfbMode()
        present()
        gpu.enabled.withLock { $0 = false }
        #expect(display.checkSource() == nil)
        clock.advance(by: .seconds(1))
        display.guestRestarted()
        clock.advance(by: .seconds(5))
        #expect(display.checkSource() == nil)
        present()
        #expect(display.checkSource() == .gpu, "a new boot's first frame")
    }

    @Test func aFirmwareConfigureIsNoFallBack() {
        present()
        setRamfbMode()
        clock.advance(by: .seconds(5))
        #expect(display.checkSource() == nil)
    }

    // A runner that recorded a fall back hears of the GPU's first frame, which no report of the firmware came before.
    @Test func theGPUsFirstFrameAfterTheFirmwareAloneReportsTheGPU() {
        setRamfbMode()
        clock.advance(by: .seconds(30))
        #expect(display.checkSource() == nil, "the GPU has not drawn")
        present()
        #expect(display.checkSource() == .gpu)
    }

    @Test func aRestoreOfAGPUShownStateReportsNothing() throws {
        setRamfbMode()
        gpu.enabled.withLock { $0 = true }
        try display.restore(MachineDisplay.SavedState(showsGPU: true, scale: 2, ramfb: ramfb.mode))
        clock.advance(by: .seconds(5))
        #expect(display.checkSource() == nil)
        gpu.enabled.withLock { $0 = false }
        clock.advance(by: .seconds(1))
        _ = display.checkSource()
        clock.advance(by: .seconds(2))
        #expect(display.checkSource() == .firmware, "the restored GPU drew")
    }

    @Test func aCheckLeavesTheEpochAndTheKeptFrame() throws {
        setRamfbMode()
        present()
        let before = current().frame.epoch
        _ = try #require(display.image())
        gpu.enabled.withLock { $0 = false }
        #expect(display.checkSource() == nil)
        clock.advance(by: .seconds(3))
        #expect(display.checkSource() == .firmware)
        gpu.enabled.withLock { $0 = true }
        #expect(current().frame.epoch == before, "the check noted no size")
    }

    @Test func theShownFramebufferNamesItsSource() {
        setRamfbMode()
        #expect(current().isGPU == false)
        present()
        #expect(current().isGPU == true)
    }
}
