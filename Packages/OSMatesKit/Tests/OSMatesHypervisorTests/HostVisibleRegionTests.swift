import Foundation
import OSMatesGPU
import Synchronization
import Testing

@testable import OSMatesHypervisor

// ADR-0193: the host-visible region behind BAR 2, its capability, where its pages reach the guest as the BAR moves,
// and the maps and unmaps it refuses.
@Suite(.timeLimit(.minutes(1))) struct HostVisibleRegionTests {
    static let page: UInt64 = 16384
    static let window: Range<UInt64> = (8 << 30)..<(16 << 30)

    final class Answers: Sendable {
        let list = Mutex<[String?]>([])

        var done: @Sendable ((any Error)?) -> Void {
            { [self] error in list.withLock { $0.append(error.map { String(describing: $0) }) } }
        }

        func taken() -> [String?] {
            list.withLock { list in
                defer { list.removeAll() }
                return list
            }
        }
    }

    // Pages of the Mac's, as the renderer's shared memory is.
    static func pages(_ count: Int) -> UnsafeMutableRawPointer {
        UnsafeMutableRawPointer.allocate(byteCount: count * Int(page), alignment: Int(page))
    }

    // VIRTIO_PCI_CAP_SHARED_MEMORY_CFG with shmid 1 on BAR 2, 4 GiB long, and BAR 2 a 64-bit prefetchable one of that
    // size, which sizing finds.
    @Test func describesTheRegionBehindBAR2() throws {
        let harness = try AcceleratedGPUHarness()
        defer { harness.device.stop() }
        let capability = try #require(harness.virtioCapabilities[8])
        #expect(capability.count == 24 && capability[4] == 2 && capability[5] == 1)
        #expect(Array(capability[8..<24]) == V.words(0, 0, 0, 1), "offset 0, length 1 << 32")
        #expect(harness.virtioCapabilities[5] != nil, "VIRTIO_PCI_CAP_PCI_CFG stays")
        let device = harness.device
        #expect(device.readConfiguration(at: 0x18, width: 4) == 0b1100, "64-bit and prefetchable")
        device.writeConfiguration(0xFFFF_FFFF, at: 0x18, width: 4)
        device.writeConfiguration(0xFFFF_FFFF, at: 0x1C, width: 4)
        let size =
            ~(UInt64(device.readConfiguration(at: 0x1C, width: 4)) << 32
            | (device.readConfiguration(at: 0x18, width: 4) & ~0xF)) &+ 1
        #expect(size == GPULimits.hostVisibleSize)
        #expect(device.barSizes.contains { $0.index == 2 && $0.size == 4 << 30 })
    }

    @Test func aGPUWithoutTheRegionHasNeitherBARNorCapability() throws {
        let harness = try AcceleratedGPUHarness(hostVisible: false)
        defer { harness.device.stop() }
        #expect(harness.virtioCapabilities[8] == nil && harness.virtioCapabilities[5] != nil)
        harness.device.writeConfiguration(0xFFFF_FFFF, at: 0x18, width: 4)
        #expect(harness.device.readConfiguration(at: 0x18, width: 4) == 0)
        #expect(harness.driver.configuration(12, width: 4) == 2, "VIRGL and VIRGL2: Venus needs the region")
        harness.start()
        #expect(harness.type(V.contextCreate(1, capset: 2)) == 0x1100)
        #expect(harness.type(V.createBlob(1, size: Self.page)) == 0x1100)
        #expect(harness.type(V.mapBlob(1, at: 0)) == 0x1200, "nothing to map into")
    }

    // A blob mapped before the firmware places the BAR reaches the guest once it does, moves with it, and leaves while
    // decoding is off or the BAR is outside the window.
    @Test func mapsBlobsWhereTheBARDecodesAndFollowsItsMoves() throws {
        let harness = try AcceleratedGPUHarness()
        defer { harness.device.stop() }
        harness.start()
        #expect(harness.type(V.contextCreate(1, capset: 4)) == 0x1100)
        #expect(harness.type(V.createBlob(1, size: Self.page)) == 0x1100)
        let mapped = try #require(harness.send(V.mapBlob(1, at: 2 * Self.page)))
        #expect(V.type(of: mapped) == 0x1106 && mapped.le(UInt32.self, at: 24) == 1, "cached")
        let region = try #require(harness.device.hostVisible)
        #expect(region.mapped == [2 * Self.page: Self.page] && region.guestAddress == nil)
        #expect(harness.space.takeCalls().isEmpty, "the BAR decodes nowhere yet")
        let base = harness.window.lowerBound
        harness.placeRegion(at: base)
        #expect(region.guestAddress == base)
        #expect(harness.space.takeCalls() == [.map(address: base + 2 * Self.page, length: Self.page)])
        let moved = base + (4 << 30)
        harness.placeRegion(at: moved)
        #expect(
            harness.space.takeCalls() == [
                .unmap(address: base + 2 * Self.page, length: Self.page),
                .map(address: moved + 2 * Self.page, length: Self.page),
            ])
        harness.device.writeConfiguration(0b100, at: 0x04, width: 2)
        #expect(region.guestAddress == nil && harness.space.current.mapped.isEmpty, "memory decoding is off")
        harness.device.writeConfiguration(0b110, at: 0x04, width: 2)
        #expect(harness.space.current.mapped.keys.sorted() == [moved + 2 * Self.page])
        harness.placeRegion(at: harness.window.upperBound)
        #expect(region.guestAddress == nil && harness.space.current.mapped.isEmpty, "past the window")
        harness.placeRegion(at: base)
        _ = harness.space.takeCalls()
        #expect(harness.type(V.unmapBlob(1)) == 0x1100)
        #expect(harness.space.takeCalls() == [.unmap(address: base + 2 * Self.page, length: Self.page)])
        #expect(region.mapped.isEmpty && harness.renderer.current.maps.isEmpty)
        #expect(harness.space.current.violations.isEmpty && harness.renderer.current.violations.isEmpty)
    }

    // A conventional reset leaves the BAR unassigned and the renderer lets go of the blobs it mapped.
    @Test func aResetTakesTheRegionAway() throws {
        let harness = try AcceleratedGPUHarness()
        defer { harness.device.stop() }
        harness.start()
        harness.placeRegion(at: harness.window.lowerBound)
        #expect(harness.type(V.contextCreate(1, capset: 4)) == 0x1100)
        #expect(harness.type(V.createBlob(1, size: 2 * Self.page)) == 0x1100)
        #expect(harness.type(V.mapBlob(1, at: 0)) == 0x1106)
        #expect(harness.space.current.mapped.count == 1)
        harness.device.reset()
        harness.device.finishWork()
        #expect(harness.device.hostVisible?.guestAddress == nil && harness.device.hostVisible?.mapped.isEmpty == true)
        #expect(harness.space.current.mapped.isEmpty && harness.renderer.current.maps.isEmpty)
        #expect(harness.space.current.violations.isEmpty && harness.renderer.current.violations.isEmpty)
    }

    // Off the Mac's pages, over another blob's memory or past the region's end: ERR_INVALID_PARAMETER, and nothing
    // reaches the guest.
    @Test func refusesBlobMapsOffPagesOverOthersOrPastTheEnd() throws {
        let harness = try AcceleratedGPUHarness()
        defer { harness.device.stop() }
        harness.start()
        harness.placeRegion(at: harness.window.lowerBound)
        #expect(harness.type(V.contextCreate(1, capset: 4)) == 0x1100)
        #expect(harness.type(V.createBlob(1, size: 4096)) == 0x1205, "a size off the pages")
        #expect(harness.type(V.createBlob(1, size: Self.page)) == 0x1100)
        #expect(harness.type(V.createBlob(2, size: 2 * Self.page)) == 0x1100)
        #expect(harness.type(V.mapBlob(1, at: 4096)) == 0x1205, "Linux before 7.2 places blobs on 4 KiB pages")
        #expect(harness.type(V.mapBlob(2, at: GPULimits.hostVisibleSize - Self.page)) == 0x1205)
        #expect(harness.type(V.mapBlob(2, at: UInt64.max - Self.page + 1)) == 0x1205)
        #expect(harness.type(V.mapBlob(1, at: Self.page)) == 0x1106)
        #expect(harness.type(V.mapBlob(2, at: 0)) == 0x1205, "over blob 1")
        #expect(harness.type(V.mapBlob(1, at: 4 * Self.page)) == 0x1200, "blob 1 is mapped")
        #expect(harness.type(V.mapBlob(2, at: 2 * Self.page)) == 0x1106)
        #expect(harness.type(V.unmapBlob(3)) == 0x1203)
        #expect(harness.type(V.unmapBlob(2)) == 0x1100)
        #expect(harness.type(V.unmapBlob(2)) == 0x1200, "no longer mapped")
        let base = harness.window.lowerBound
        #expect(harness.space.current.mapped.keys.sorted() == [base + Self.page])
        #expect(harness.space.current.violations.isEmpty && harness.renderer.current.violations.isEmpty)
    }

    // The region checks what it is handed itself, whatever the device checked before.
    @Test func refusesWhatIsNotWholePagesInsideOrIsMappedAlready() {
        let space = RecordedAddressSpace()
        let region = HostVisibleRegion(size: 64 * Self.page, window: Self.window, space: space.space)
        region.place(at: Self.window.lowerBound)
        let memory = Self.pages(4)
        defer { memory.deallocate() }
        let answers = Answers()
        region.map(memory + 4096, at: 0, length: Self.page, done: answers.done)
        region.map(memory, at: 4096, length: Self.page, done: answers.done)
        region.map(memory, at: 0, length: 4096, done: answers.done)
        region.map(memory, at: 0, length: 0, done: answers.done)
        region.map(memory, at: 63 * Self.page, length: 2 * Self.page, done: answers.done)
        region.map(memory, at: UInt64.max - Self.page + 1, length: Self.page, done: answers.done)
        region.map(memory, at: Self.page, length: 2 * Self.page, done: answers.done)
        region.map(memory + Int(Self.page), at: 2 * Self.page, length: Self.page, done: answers.done)
        region.map(memory + Int(Self.page), at: 0, length: 2 * Self.page, done: answers.done)
        #expect(
            answers.taken() == [
                "off the Mac's 16 KiB pages", "off the Mac's 16 KiB pages", "off the Mac's 16 KiB pages",
                "past the region's end", "past the region's end", "past the region's end", nil,
                "over the mapping at 16384", "over the mapping at 16384",
            ])
        region.unmap(at: 2 * Self.page, length: Self.page, done: answers.done)
        region.unmap(at: Self.page, length: Self.page, done: answers.done)
        region.unmap(at: Self.page, length: 2 * Self.page, done: answers.done)
        #expect(
            answers.taken() == [
                "nothing of that length is mapped at 32768", "nothing of that length is mapped at 16384", nil,
            ])
        #expect(region.mapped.isEmpty && space.current.mapped.isEmpty && space.current.violations.isEmpty)
    }

    // Hypervisor.framework's refusal of a map reaches the device, and the region keeps nothing of it.
    @Test func tellsAMapTheHypervisorRefused() {
        let space = RecordedAddressSpace()
        let region = HostVisibleRegion(size: 64 * Self.page, window: Self.window, space: space.space)
        region.place(at: Self.window.lowerBound)
        space.update { $0.refusesMaps = true }
        let memory = Self.pages(1)
        defer { memory.deallocate() }
        let answers = Answers()
        region.map(memory, at: 0, length: Self.page, done: answers.done)
        #expect(answers.taken().first??.contains("Refused") == true)
        #expect(region.mapped.isEmpty)
    }

    // Only whole inside the window, at a base on the Mac's pages, does the region reach the guest.
    @Test func placesTheRegionOnlyWholeInsideTheWindow() {
        let space = RecordedAddressSpace()
        let region = HostVisibleRegion(window: Self.window, space: space.space)
        let window = Self.window
        for (address, placed) in [
            (window.lowerBound, true), (window.lowerBound + (4 << 30), true),
            (window.lowerBound + (4 << 30) + 1, false),
            (window.lowerBound + (4 << 30) + Self.page, false), (window.lowerBound - Self.page, false),
            (UInt64(0x1000_0000), false), (UInt64.max - Self.page + 1, false),
        ] {
            region.place(at: address)
            #expect((region.guestAddress != nil) == placed, "\(address)")
        }
        region.place(at: nil)
        #expect(region.guestAddress == nil)
    }
}
