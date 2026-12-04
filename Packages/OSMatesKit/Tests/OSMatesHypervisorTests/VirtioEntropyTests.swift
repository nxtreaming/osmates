import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesHypervisor

// The test plays Linux's virtio_rng and EDK2's VirtioRngDxe (VIRTIO 1.3, 5.4, ADR-0227).
@Suite(.timeLimit(.minutes(1))) final class VirtioEntropyTests {
    let driver = VirtioDriver()
    var device: VirtioEntropy!

    init() {
        device = makeDevice()
        driver.attach(device)
    }

    deinit {
        device.stop()
    }

    func makeDevice() -> VirtioEntropy {
        let sender = driver.interruptSender
        return VirtioEntropy(memory: driver.memory, interruptLine: sender.line, sendMessage: sender.message)
    }

    func start() {
        driver.start(features: VirtioPCIFunction.version1, queueSizes: [16])
    }

    // What the device wrote into each one-buffer request since the last call.
    func filled() -> [[UInt8]] {
        driver.used(on: VirtioEntropy.Queue.request).map { head, written in
            driver.read(driver.buffers(ofChain: head, on: VirtioEntropy.Queue.request)[0], count: written)
        }
    }

    @Test func describesItself() {
        #expect(device.readConfiguration(at: 0, width: 4) == 0x1044_1AF4, "virtio-rng, non-transitional")
        #expect(device.readConfiguration(at: 0x08, width: 4) >> 8 == 0xFF_0000, "a device of no other class")
        #expect(driver.offeredFeatures & 0xFF_FFFF == 0, "no features of its own")
    }

    @Test func fillsEachRequestAtOnce() {
        start()
        for length in [32, 64, 4096] {
            driver.post(on: VirtioEntropy.Queue.request, writable: [driver.room(length)])
        }
        driver.notify(VirtioEntropy.Queue.request)
        let requests = filled()
        #expect(requests.map(\.count) == [32, 64, 4096])
        #expect(Set(requests[2]).count > 200, "random bytes, not a fill")
        #expect(requests[0] != Array(requests[1].prefix(32)))
    }

    // 5.4.6.1 lets the device place fewer bytes than the buffer holds.
    @Test func givesALargeRequestItsLimit() {
        start()
        driver.post(
            on: VirtioEntropy.Queue.request,
            writable: [driver.room(VirtioEntropy.largestRequest), driver.room(VirtioEntropy.largestRequest)])
        driver.notify(VirtioEntropy.Queue.request)
        #expect(driver.used(on: VirtioEntropy.Queue.request).map(\.written) == [VirtioEntropy.largestRequest])
    }

    @Test func aRequestBeforeTheDriverIsReadyWaitsForIt() {
        driver.start(features: VirtioPCIFunction.version1, queueSizes: [16], ready: false)
        driver.post(on: VirtioEntropy.Queue.request, writable: [driver.room(32)])
        driver.notify(VirtioEntropy.Queue.request)
        #expect(driver.used(on: VirtioEntropy.Queue.request).isEmpty)
        driver.setCommon(0x14, 15, width: 1)
        #expect(driver.used(on: VirtioEntropy.Queue.request).map(\.written) == [32])
    }

    @Test func aRestoreKeepsTheQueue() throws {
        start()
        device.quiesce()
        driver.post(on: VirtioEntropy.Queue.request, writable: [driver.room(16)])
        driver.notify(VirtioEntropy.Queue.request)
        let saved = device.capture()
        let restored = makeDevice()
        defer { restored.stop() }
        try restored.restore(saved)
        #expect(restored.capture() == saved)
        driver.takeUp(restored)
        restored.resume()
        #expect(driver.used(on: VirtioEntropy.Queue.request).map(\.written) == [16])
    }

    @Test func refusesAnotherDevicesState() {
        let other = makeDevice()
        defer { other.stop() }
        #expect(throws: HypervisorError.self) { try other.restore(.stateless) }
    }

    // A Linux guest has its socket device, its console and its entropy device, each in a disk's slot.
    @Test func takesTheSlotAfterTheConsole() throws {
        let slots = try #require(PCISlots(diskCount: 2, socket: true, console: true, entropy: true))
        #expect(slots.socket == 7 && slots.console == 8 && slots.entropy == 9)
        #expect(PCISlots(diskCount: 2, socket: true, console: true)?.entropy == nil)
        #expect(PCISlots(diskCount: 24, socket: true, console: true, entropy: true)?.entropy == 31)
        #expect(PCISlots(diskCount: 25, socket: true, console: true, entropy: true) == nil)
    }
}
