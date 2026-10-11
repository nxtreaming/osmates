import Foundation
import Synchronization
import Testing

@testable import OSMatesHypervisor

// The transport's part in work done off the vCPU threads, and its configuration change notification (VIRTIO 1.3,
// 4.1).
@Suite(.timeLimit(.minutes(1))) struct VirtioPCITests {
    // A device that takes chains when notified, as a vCPU thread would, and completes them later, as its own queue
    // would: it fills the writable part with 0xAB. A malformed chain makes it need a reset.
    final class DeferredDevice: VirtioPCIFunction, @unchecked Sendable {
        // `taken` is guarded by `deviceLock`.
        private var taken: (chains: [Virtqueue.Chain], resets: Int)?

        init(memory: GuestMemory, driver: VirtioDriver) {
            let sender = driver.interruptSender
            super.init(
                memory: memory, deviceType: 0x3F, classCode: 0xFF_0000, features: 0, queueSizes: [16],
                interruptLine: sender.line, sendMessage: sender.message)
        }

        override func process(queue index: Int) {
            do {
                taken = (try queues[index].takeAvailable(from: memory), resets)
            } catch {
                needsReset()
            }
        }

        func change() {
            deviceLock.withLock { announceConfigurationChange() }
        }

        // Returns false when a reset came since the chains were taken.
        func finish() -> Bool {
            guard let taken = deviceLock.withLock({ taken }) else { return false }
            let done = unlessReset(since: taken.resets) { () -> Bool in
                let filled = taken.chains.map { chain in
                    let bytes = Data(repeating: 0xAB, count: chain.writableLength)
                    return (chain, Virtqueue.write(bytes, into: chain, of: memory))
                }
                complete(filled, on: 0)
                return true
            }
            return done ?? false
        }
    }

    @Test func completesWorkThatNoResetInterrupted() {
        let driver = VirtioDriver()
        let device = DeferredDevice(memory: driver.memory, driver: driver)
        driver.attach(device)
        driver.start(features: VirtioPCIFunction.version1, queueSizes: [16])
        let room = driver.room(64)
        driver.post(on: 0, writable: [room])
        driver.notify(0)
        #expect(device.finish())
        #expect(driver.used(on: 0).map(\.written) == [64])
        #expect(driver.read(room) == [UInt8](repeating: 0xAB, count: 64))
        #expect(driver.interruptStatus() == 1)
    }

    // The driver resets the device and takes its buffers back: work begun before writes neither them nor the used
    // ring, since status reads 0 (4.1.4.3.2).
    @Test func dropsWorkThatAResetInterrupted() {
        let driver = VirtioDriver()
        let device = DeferredDevice(memory: driver.memory, driver: driver)
        driver.attach(device)
        driver.start(features: VirtioPCIFunction.version1, queueSizes: [16])
        let room = driver.room(64)
        driver.post(on: 0, writable: [room])
        driver.notify(0)
        driver.setCommon(0x14, 0, width: 1)
        #expect(driver.common(0x14, width: 1) == 0)
        #expect(!device.finish())
        #expect(driver.usedIndex(on: 0) == 0)
        #expect(driver.read(room) == [UInt8](repeating: 0, count: 64))
        #expect(driver.interruptStatus() == 0)
    }

    // A change of the device's configuration has a new generation and the configuration vector, or ISR bit 1 with
    // INTx (4.1.4.3, 4.1.4.5), once the driver is ready.
    @Test func announcesConfigurationChanges() {
        let driver = VirtioDriver()
        let device = DeferredDevice(memory: driver.memory, driver: driver)
        driver.attach(device)
        device.change()
        #expect(driver.common(0x15, width: 1) == 1, "the generation changes before the driver is ready")
        #expect(!driver.line && driver.interruptStatus() == 0, "but nothing is raised")

        driver.start(features: VirtioPCIFunction.version1, queueSizes: [16])
        device.change()
        #expect(driver.common(0x15, width: 1) == 2)
        #expect(driver.line)
        #expect(driver.interruptStatus() == 2)
        #expect(!driver.line)

        driver.start(features: VirtioPCIFunction.version1, queueSizes: [16], vectors: true)
        device.change()
        #expect(driver.messages == [100], "vector 0, the configuration's")
        #expect(driver.interruptStatus() == 0)
    }

    // The transport offers indirect descriptors and the event index to every device, beside its own features.
    @Test func offersIndirectDescriptorsAndTheEventIndex() {
        let driver = VirtioDriver()
        let device = DeferredDevice(memory: driver.memory, driver: driver)
        driver.attach(device)
        #expect(driver.offeredFeatures == 1 << 28 | 1 << 29 | 1 << 32)
        #expect(driver.common(0x18, width: 2) == 16, "the queue's largest size")
        driver.setCommon(0x18, 32, width: 2)
        #expect(driver.common(0x18, width: 2) == 16, "no larger")
    }

    // A driver's indirect tables and its event index are the device's only once it took the feature.
    @Test func followsTheTransportFeaturesTheDriverTook() {
        let driver = VirtioDriver()
        let device = DeferredDevice(memory: driver.memory, driver: driver)
        driver.attach(device)
        driver.start(features: VirtioPCIFunction.version1, queueSizes: [16])
        driver.post(on: 0, writable: [driver.room(16)])
        driver.notify(0)
        #expect(device.finish())
        #expect(driver.availableEvent(on: 0) == 0, "avail_event is not the device's")
        driver.post(on: 0, writable: [driver.room(16)], indirect: true)
        driver.notify(0)
        #expect(driver.common(0x14, width: 1) & 64 != 0, "DEVICE_NEEDS_RESET for an indirect table")

        driver.start(
            features: VirtioPCIFunction.version1 | VirtioPCIFunction.indirectDescriptors
                | VirtioPCIFunction.eventIndex, queueSizes: [16])
        driver.post(on: 0, writable: [driver.room(16)], indirect: true)
        driver.notify(0)
        #expect(device.finish())
        #expect(driver.used(on: 0).map(\.written) == [16])
        #expect(driver.availableEvent(on: 0) == 1, "the next chain's notification")
    }

    // A queue whose rings are not in memory stays disabled, and the device needs a reset (2.1.2). An enabled queue
    // keeps its size and rings.
    @Test func enablesOnlyQueuesWhoseRingsAreInMemory() {
        let end = VirtioDriver.base + UInt64(VirtioDriver.memorySize)
        let valid = (VirtioDriver.base, VirtioDriver.base + 0x4000, VirtioDriver.base + 0x5000)
        let cases: [(String, (UInt64, UInt64, UInt64))] = [
            ("a descriptor table at the top of the address space", (0xFFFF_FFFF_FFFF_FF00, valid.1, valid.2)),
            ("a driver area at the top of the address space", (valid.0, 0xFFFF_FFFF_FFFF_FFFE, valid.2)),
            ("a device area past the end of memory", (valid.0, valid.1, end - 8)),
        ]
        for (name, rings) in cases {
            let driver = VirtioDriver()
            let device = DeferredDevice(memory: driver.memory, driver: driver)
            driver.attach(device)
            for status: UInt64 in [0, 1, 3] {
                driver.setCommon(0x14, status, width: 1)
            }
            driver.setCommon(0x08, 1)
            driver.setCommon(0x0C, 1)
            driver.setCommon(0x14, 11, width: 1)
            driver.setCommon(0x16, 0, width: 2)
            driver.setCommon(0x20, rings.0, width: 8)
            driver.setCommon(0x28, rings.1, width: 8)
            driver.setCommon(0x30, rings.2, width: 8)
            driver.setCommon(0x1C, 1, width: 2)
            #expect(driver.common(0x1C, width: 2) == 0, "\(name)")
            #expect(driver.common(0x14, width: 1) & 64 != 0, "\(name)")
        }

        let driver = VirtioDriver()
        let device = DeferredDevice(memory: driver.memory, driver: driver)
        driver.attach(device)
        driver.start(features: VirtioPCIFunction.version1, queueSizes: [16])
        driver.setCommon(0x16, 0, width: 2)
        driver.setCommon(0x20, 0xFFFF_FFFF_FFFF_FF00, width: 8)
        driver.setCommon(0x18, 8, width: 2)
        #expect(driver.common(0x20, width: 8) == valid.0)
        #expect(driver.common(0x18, width: 2) == 16)
        let room = driver.room(8)
        driver.post(on: 0, writable: [room])
        driver.notify(0)
        #expect(device.finish())
        #expect(driver.used(on: 0).map(\.written) == [8])
    }
}
