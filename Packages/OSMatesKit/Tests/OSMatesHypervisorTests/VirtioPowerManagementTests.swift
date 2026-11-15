import Foundation
import Testing

@testable import OSMatesHypervisor

// A Linux machine's virtio functions have D3hot with No_Soft_Reset, so that Linux's virtio_pci_suspend leaves each
// device as it is through suspend to idle instead of freezing it, which virtio-fs refuses (ADR-0178).
@Suite(.timeLimit(.minutes(1))) struct VirtioPowerManagementTests {
    // Completes what the driver made available on queue 0 when asked, as a device's own queue would.
    final class LaterDevice: VirtioPCIFunction, @unchecked Sendable {
        // Guarded by `deviceLock`.
        private var taken: [Virtqueue.Chain] = []

        init(driver: VirtioDriver, powerManaged: Bool) {
            let sender = driver.interruptSender
            super.init(
                memory: driver.memory, deviceType: 0x3F, classCode: 0xFF_0000, features: 0, queueSizes: [16],
                powerManaged: powerManaged, interruptLine: sender.line, sendMessage: sender.message)
        }

        override func process(queue index: Int) {
            taken += (try? queues[index].takeAvailable(from: memory)) ?? []
        }

        func finish() {
            deviceLock.withLock {
                complete(taken.map { (chain: $0, written: 0) }, on: 0)
                taken = []
            }
        }
    }

    static func capabilities(of function: PCIFunction) -> [(id: UInt8, offset: Int)] {
        var found: [(id: UInt8, offset: Int)] = []
        var next = Int(function.readConfiguration(at: 0x34, width: 1))
        while next != 0, found.count < 48 {
            found.append((UInt8(function.readConfiguration(at: next, width: 1)), next))
            next = Int(function.readConfiguration(at: next + 1, width: 1))
        }
        return found
    }

    @Test func listsD3hotWithNoSoftResetAndNoPME() throws {
        let driver = VirtioDriver()
        let device = LaterDevice(driver: driver, powerManaged: true)
        let found = Self.capabilities(of: device)
        let pm = try #require(found.first { $0.id == 0x01 }?.offset)
        #expect(device.powerManagement == pm)
        let last = try #require(found.last)
        #expect(last.id == 0x09 && device.readConfiguration(at: last.offset + 3, width: 1) == 5, "PCI_CFG stays last")
        #expect(device.readConfiguration(at: pm + 2, width: 2) == 0b011, "version 1.2, no PME from any state")
        #expect(device.readConfiguration(at: pm + 4, width: 2) == 1 << 3, "D0 with No_Soft_Reset")

        // D3hot with PME_En and PME_Status written: neither sticks.
        device.writeConfiguration(0x8103, at: pm + 4, width: 2)
        #expect(device.powerState == .d3hot)
        #expect(device.readConfiguration(at: pm + 4, width: 2) == 1 << 3 | 3)
        #expect(!device.powerEventEnabled)
        // D1, which it lacks, is not taken.
        device.writeConfiguration(1, at: pm + 4, width: 2)
        #expect(device.powerState == .d3hot)
        device.writeConfiguration(0, at: pm + 4, width: 2)
        #expect(device.powerState == .d0)
    }

    @Test func aWindowsMachinesFunctionHasNone() {
        let driver = VirtioDriver()
        let device = LaterDevice(driver: driver, powerManaged: false)
        #expect(device.powerManagement == nil)
        #expect(!Self.capabilities(of: device).contains { $0.id == 0x01 })
        let sender = driver.interruptSender
        let linux = VirtioFileSystem(
            memory: driver.memory, server: VirtioFileSystemTests.FakeServer().server, powerManaged: true,
            interruptLine: sender.line, sendMessage: sender.message)
        #expect(linux.powerManagement != nil)
    }

    // Through D3hot the device keeps its status, features and queues, decodes nothing, and the message for work it
    // finished meanwhile goes once the function is back in D0.
    @Test func keepsTheDeviceThroughD3hot() throws {
        let driver = VirtioDriver()
        let device = LaterDevice(driver: driver, powerManaged: true)
        let pm = try #require(device.powerManagement)
        driver.attach(device)
        driver.start(features: VirtioPCIFunction.version1, queueSizes: [16], vectors: true)
        let room = driver.room(16)
        driver.post(on: 0, writable: [room])
        driver.notify(0)
        let resets = device.resets

        device.writeConfiguration(3, at: pm + 4, width: 2)
        #expect(device.decodedBARs.isEmpty)
        device.finish()
        #expect(driver.usedIndex(on: 0) == 1)
        #expect(driver.messages.isEmpty, "no message in D3hot")

        device.writeConfiguration(0, at: pm + 4, width: 2)
        #expect(driver.messages == [101], "queue 0's vector once back in D0")
        #expect(device.decodedBARs.map { $0.address } == [0x1000_0000])
        #expect(device.resets == resets)
        #expect(driver.common(0x14, width: 1) == 15, "DRIVER_OK and FEATURES_OK kept")
        #expect(device.negotiatedFeatures == VirtioPCIFunction.version1)
        driver.setCommon(0x16, 0, width: 2)
        #expect(driver.common(0x1C, width: 2) == 1, "queue 0 still enabled")
    }
}
