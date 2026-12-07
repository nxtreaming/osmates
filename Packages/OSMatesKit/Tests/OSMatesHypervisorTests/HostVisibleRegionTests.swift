import Foundation
import OSMatesDomain
import OSMatesGPU
import Synchronization
import Testing

@testable import OSMatesHypervisor

// ADR-0193: the host-visible region behind BAR 2, its capability, where its pages reach the guest as the BAR moves,
// and the maps and unmaps it refuses. Most tests keep the Mac's 16 KiB pages, a Linux guest's VM's, where a 4 KiB
// offset is off them; the 4 KiB tests take a Windows guest's pages and those of a Linux guest whose driver needs them.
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

    // Off the region's pages, over another blob's memory or past the region's end: ERR_INVALID_PARAMETER, and nothing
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
        #expect(harness.type(V.mapBlob(1, at: 4096)) == 0x1205, "a 4 KiB offset is off 16 KiB pages")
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

    // A driver that takes no BLOB_ALIGNMENT, Linux's before 7.2 or a Windows 3D driver, gets Venus on a VM of 4 KiB
    // pages, and its blobs reach the guest where it placed them: Linux's from the region's start, Windows' from half the
    // region up as it places its own. A region of the Mac's 16 KiB pages, a Linux VM's until its machine records the
    // driver or Virtualization.framework's, gives none.
    @Test(arguments: [GuestOperatingSystem.linux, .windows])
    func givesVenusToADriverWithoutBlobAlignmentOn4KiBPages(_ system: GuestOperatingSystem) throws {
        let features = AcceleratedGPUHarness.features & ~UInt64(GPUFeatures.blobAlignment.rawValue)
        let harness = try AcceleratedGPUHarness(system: system, page: 4096)
        defer { harness.device.stop() }
        harness.start(features: features)
        let base = harness.window.lowerBound
        harness.placeRegion(at: base)
        let first = system == .windows ? GPULimits.hostVisibleSize / 2 : 0
        #expect(harness.type(V.contextCreate(1, capset: 4)) == 0x1100)
        #expect(harness.type(V.createBlob(1, size: 4096)) == 0x1100)
        #expect(harness.type(V.createBlob(2, size: 3 * 4096)) == 0x1100)
        #expect(harness.type(V.mapBlob(1, at: first + 4096)) == 0x1106)
        #expect(harness.type(V.mapBlob(2, at: first + 8192)) == 0x1106, "the page after blob 1")
        #expect(harness.type(V.mapBlob(2, at: first + 2048)) == 0x1200, "blob 2 is mapped")
        #expect(
            harness.space.current.mapped.mapValues { $0.length } == [
                base + first + 4096: 4096, base + first + 8192: 12288,
            ])
        #expect(harness.space.current.violations.isEmpty && harness.renderer.current.violations.isEmpty)

        let mac = try AcceleratedGPUHarness(system: system, page: Self.page)
        defer { mac.device.stop() }
        mac.start(features: features)
        #expect(mac.type(V.contextCreate(1, capset: 4)) == 0x1205, "16 KiB pages need BLOB_ALIGNMENT")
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
                "off the region's 16 KiB pages", "off the region's 16 KiB pages", "off the region's 16 KiB pages",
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

    // A VM of 4 KiB pages: blobs, holes and scratch pages keep to them, and the Mac's memory behind a blob may start
    // 4 KiB into one of its own pages, as Hypervisor.framework takes at that granule.
    @Test func keepsToTheVMsPagesWhenTheyAre4KiB() {
        let space = RecordedAddressSpace(page: 4096)
        let region = HostVisibleRegion(size: 64 * Self.page, window: Self.window, page: 4096, space: space.space)
        let base = Self.window.lowerBound
        region.place(at: base)
        let memory = Self.pages(2)
        defer { memory.deallocate() }
        let answers = Answers()
        region.map(memory, at: 4096, length: 4096, done: answers.done)
        region.map(memory + 4096, at: 8192, length: 12288, done: answers.done)
        region.map(memory + 2048, at: 32768, length: 4096, done: answers.done)
        region.map(memory, at: 34816, length: 4096, done: answers.done)
        region.map(memory, at: 40960, length: 2048, done: answers.done)
        region.map(memory, at: 16384, length: 4096, done: answers.done)
        #expect(
            answers.taken() == [
                nil, nil, "off the region's 4 KiB pages", "off the region's 4 KiB pages",
                "off the region's 4 KiB pages", "over the mapping at 8192",
            ])
        #expect(
            space.takeCalls() == [
                .map(address: base + 4096, length: 4096), .map(address: base + 8192, length: 12288),
            ])
        #expect(region.fault(at: base + 0x10) == .scratch(isFirst: true))
        #expect(region.fault(at: base + 20480 + 8) == .scratch(isFirst: false), "the page after the second blob")
        #expect(region.fault(at: base + 4096 + 8) == .mapped && region.fault(at: base + 16384) == .mapped)
        #expect(space.takeCalls() == [.map(address: base, length: 4096), .map(address: base + 20480, length: 4096)])
        #expect(region.scratchPages == [0, 20480] && region.mapped == [4096: 4096, 8192: 12288])
        #expect(space.current.violations.isEmpty)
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

    // A placed region of 64 pages, with a blob of one page at page 2.
    static func placedWithABlob(_ space: RecordedAddressSpace, memory: UnsafeMutableRawPointer) -> HostVisibleRegion {
        let region = HostVisibleRegion(size: 64 * page, window: window, space: space.space)
        region.place(at: window.lowerBound)
        region.map(memory, at: 2 * page, length: page) { _ in }
        _ = space.takeCalls()
        return region
    }

    // Every hole the guest faults on shows the same zeroed page.
    @Test func aFaultInAHoleMapsTheScratchPage() throws {
        let space = RecordedAddressSpace()
        let memory = Self.pages(1)
        defer { memory.deallocate() }
        let region = Self.placedWithABlob(space, memory: memory)
        let base = Self.window.lowerBound
        #expect(region.fault(at: base + 5 * Self.page + 0x24) == .scratch(isFirst: true))
        #expect(space.takeCalls() == [.map(address: base + 5 * Self.page, length: Self.page)])
        #expect(region.fault(at: base + 7 * Self.page) == .scratch(isFirst: false))
        #expect(space.takeCalls() == [.map(address: base + 7 * Self.page, length: Self.page)])
        let scratch = try #require(space.current.mapped[base + 5 * Self.page]?.host)
        #expect(space.current.mapped[base + 7 * Self.page]?.host == scratch && scratch != UInt(bitPattern: memory))
        let bytes = try #require(UnsafeRawPointer(bitPattern: scratch))
        #expect(UnsafeRawBufferPointer(start: bytes, count: Int(Self.page)).allSatisfy { $0 == 0 })
        #expect(region.scratchPages == [5 * Self.page, 7 * Self.page] && region.scratchFaults == 2)
        #expect(region.mapped == [2 * Self.page: Self.page] && space.current.violations.isEmpty)
    }

    // The blob's page, another fault's scratch page, past the region, outside the window or not placed.
    @Test func aFaultOnAMappedPageOrOutsideTheRegionMapsNothing() {
        let space = RecordedAddressSpace()
        let memory = Self.pages(1)
        defer { memory.deallocate() }
        let region = Self.placedWithABlob(space, memory: memory)
        let base = Self.window.lowerBound
        #expect(region.fault(at: base + 2 * Self.page + 8) == .mapped)
        #expect(region.fault(at: base + 3 * Self.page) == .scratch(isFirst: true))
        _ = space.takeCalls()
        #expect(region.fault(at: base + 3 * Self.page + 0x100) == .mapped, "another vCPU's fault got there first")
        for address in [base + 64 * Self.page, base - 1, Self.window.upperBound, UInt64(0x1000_0000)] {
            #expect(region.fault(at: address) == nil, "\(address)")
        }
        #expect(space.takeCalls().isEmpty && region.scratchFaults == 1)
        let unplaced = HostVisibleRegion(size: 64 * Self.page, window: Self.window, space: space.space)
        #expect(unplaced.fault(at: base) == nil && space.takeCalls().isEmpty)
    }

    // A blob mapped over scratch pages takes their place; the pages it does not cover keep theirs.
    @Test func aBlobMappedOverScratchPagesReplacesThem() {
        let space = RecordedAddressSpace()
        let region = HostVisibleRegion(size: 64 * Self.page, window: Self.window, space: space.space)
        let base = Self.window.lowerBound
        region.place(at: base)
        for page: UInt64 in [5, 4, 9] {
            _ = region.fault(at: base + page * Self.page)
        }
        _ = space.takeCalls()
        let memory = Self.pages(2)
        defer { memory.deallocate() }
        let answers = Answers()
        region.map(memory, at: 4 * Self.page, length: 2 * Self.page, done: answers.done)
        #expect(answers.taken() == [nil])
        #expect(
            space.takeCalls() == [
                .unmap(address: base + 4 * Self.page, length: Self.page),
                .unmap(address: base + 5 * Self.page, length: Self.page),
                .map(address: base + 4 * Self.page, length: 2 * Self.page),
            ])
        #expect(region.scratchPages == [9 * Self.page] && region.mapped == [4 * Self.page: 2 * Self.page])
        #expect(space.current.mapped[base + 4 * Self.page]?.host == UInt(bitPattern: memory))
        #expect(region.fault(at: base + 5 * Self.page) == .mapped && space.current.violations.isEmpty)
    }

    // The blob's unmap leaves a hole like any other, which the next fault fills with the scratch page.
    @Test func anUnmapLeavesAHoleThatFaultsAgain() {
        let space = RecordedAddressSpace()
        let memory = Self.pages(1)
        defer { memory.deallocate() }
        let region = Self.placedWithABlob(space, memory: memory)
        let base = Self.window.lowerBound
        let answers = Answers()
        region.unmap(at: 2 * Self.page, length: Self.page, done: answers.done)
        #expect(answers.taken() == [nil])
        #expect(region.fault(at: base + 2 * Self.page + 0x40) == .scratch(isFirst: true))
        #expect(
            space.takeCalls() == [
                .unmap(address: base + 2 * Self.page, length: Self.page),
                .map(address: base + 2 * Self.page, length: Self.page),
            ])
        #expect(region.mapped.isEmpty && region.scratchPages == [2 * Self.page] && space.current.violations.isEmpty)
    }

    // Once the BAR decodes again, only a new fault maps a scratch page.
    @Test func aMovedBARTakesTheScratchPagesAndOneThatStopsDecodingDropsThem() {
        let space = RecordedAddressSpace()
        let memory = Self.pages(1)
        defer { memory.deallocate() }
        let region = Self.placedWithABlob(space, memory: memory)
        let base = Self.window.lowerBound
        _ = region.fault(at: base + 6 * Self.page)
        _ = space.takeCalls()
        let moved = base + (4 << 30)
        region.place(at: moved)
        #expect(
            space.takeCalls() == [
                .unmap(address: base + 6 * Self.page, length: Self.page),
                .map(address: moved + 6 * Self.page, length: Self.page),
                .unmap(address: base + 2 * Self.page, length: Self.page),
                .map(address: moved + 2 * Self.page, length: Self.page),
            ])
        #expect(region.scratchPages == [6 * Self.page])
        #expect(region.fault(at: base + 6 * Self.page) == nil, "the old place is no longer the region's")
        region.place(at: nil)
        #expect(
            space.takeCalls() == [
                .unmap(address: moved + 6 * Self.page, length: Self.page),
                .unmap(address: moved + 2 * Self.page, length: Self.page),
            ])
        #expect(region.scratchPages.isEmpty && region.mapped == [2 * Self.page: Self.page])
        region.place(at: moved)
        #expect(space.takeCalls() == [.map(address: moved + 2 * Self.page, length: Self.page)])
        #expect(region.fault(at: moved + 6 * Self.page) == .scratch(isFirst: false))
        #expect(space.current.mapped.keys.sorted() == [moved + 2 * Self.page, moved + 6 * Self.page])
        #expect(space.current.violations.isEmpty)
    }

    // Through the device: decoding off, the driver's reset and a conventional reset.
    @Test func decodingOffAndResetsLeaveNoScratchPages() throws {
        let harness = try AcceleratedGPUHarness()
        defer { harness.device.stop() }
        harness.start()
        let base = harness.window.lowerBound
        harness.placeRegion(at: base)
        let region = try #require(harness.device.hostVisible)
        #expect(harness.type(V.contextCreate(1, capset: 4)) == 0x1100)
        #expect(harness.type(V.createBlob(1, size: Self.page)) == 0x1100)
        #expect(harness.type(V.mapBlob(1, at: 0)) == 0x1106)
        #expect(region.fault(at: base + Self.page) == .scratch(isFirst: true))
        harness.device.writeConfiguration(0b100, at: 0x04, width: 2)
        #expect(region.scratchPages.isEmpty && harness.space.current.mapped.isEmpty, "memory decoding is off")
        harness.device.writeConfiguration(0b110, at: 0x04, width: 2)
        #expect(harness.space.current.mapped.keys.sorted() == [base])
        #expect(region.fault(at: base + Self.page) == .scratch(isFirst: false))
        harness.driver.setCommon(0x14, 0, width: 1)
        harness.device.finishWork()
        #expect(region.mapped.isEmpty && region.guestAddress == base, "the driver's reset unmaps the blobs")
        #expect(region.scratchPages.isEmpty && harness.space.current.mapped.isEmpty, "and drops the scratch pages")
        #expect(region.fault(at: base) == .scratch(isFirst: false), "a view of the dropped blob")
        harness.device.reset()
        harness.device.finishWork()
        #expect(region.guestAddress == nil && region.mapped.isEmpty && region.scratchPages.isEmpty)
        #expect(harness.space.current.mapped.isEmpty && harness.space.current.violations.isEmpty)
        #expect(region.scratchFaults == 3)
    }

    // Its scratch pages stay behind when the BAR moves, so the blob can reach the new place.
    @Test func aBlobThatDidNotFollowTheBARGetsTheScratchPage() {
        let space = RecordedAddressSpace()
        let memory = Self.pages(1)
        defer { memory.deallocate() }
        let region = Self.placedWithABlob(space, memory: memory)
        let moved = Self.window.lowerBound + (4 << 30)
        space.update { $0.refusesMaps = true }
        region.place(at: moved)
        space.update { $0.refusesMaps = false }
        _ = space.takeCalls()
        #expect(region.fault(at: moved + 2 * Self.page) == .scratch(isFirst: true))
        #expect(space.takeCalls() == [.map(address: moved + 2 * Self.page, length: Self.page)])
        #expect(region.fault(at: moved + 2 * Self.page + 0x40) == .mapped)
        region.place(at: Self.window.lowerBound)
        #expect(
            space.takeCalls() == [
                .unmap(address: moved + 2 * Self.page, length: Self.page),
                .map(address: Self.window.lowerBound + 2 * Self.page, length: Self.page),
            ])
        #expect(region.scratchPages.isEmpty && region.fault(at: Self.window.lowerBound + 2 * Self.page) == .mapped)
        let answers = Answers()
        region.place(at: moved)
        space.update { $0.refusesMaps = true }
        region.place(at: Self.window.lowerBound)
        _ = space.takeCalls()
        region.unmap(at: 2 * Self.page, length: Self.page, done: answers.done)
        #expect(answers.taken() == [nil] && space.takeCalls().isEmpty, "nothing to unmap from the guest")
        #expect(region.mapped.isEmpty && region.scratchFaults == 1 && space.current.violations.isEmpty)
    }

    // A scratch page is no mapping to unmap or overlap, and a refused one leaves the fault to the vCPU.
    @Test func scratchPagesChangeNoRefusal() {
        let space = RecordedAddressSpace()
        let memory = Self.pages(1)
        defer { memory.deallocate() }
        let region = Self.placedWithABlob(space, memory: memory)
        let base = Self.window.lowerBound
        _ = region.fault(at: base + 8 * Self.page)
        let answers = Answers()
        region.unmap(at: 8 * Self.page, length: Self.page, done: answers.done)
        region.map(memory, at: 2 * Self.page, length: Self.page, done: answers.done)
        region.map(memory, at: 8 * Self.page + 4096, length: Self.page, done: answers.done)
        #expect(
            answers.taken() == [
                "nothing of that length is mapped at 131072", "over the mapping at 32768",
                "off the region's 16 KiB pages",
            ])
        #expect(region.scratchPages == [8 * Self.page])
        space.update { $0.refusesMaps = true }
        #expect(region.fault(at: base + 9 * Self.page) == nil)
        #expect(region.scratchPages == [8 * Self.page] && region.scratchFaults == 1)
    }

    // The state line's durations, which depend on when the test ran.
    static func steady(_ text: String?) -> String? {
        text?.replacing(#/[0-9]+ ms/#, with: "N ms")
    }

    // A blob's page gets it as a hole does, and the next fault there finds it.
    @Test func aFaultInTheLastPlaceWhileTheBARDoesNotDecodeMapsTheScratchPage() throws {
        let space = RecordedAddressSpace()
        let memory = Self.pages(1)
        defer { memory.deallocate() }
        let region = Self.placedWithABlob(space, memory: memory)
        let base = Self.window.lowerBound
        region.place(at: nil)
        #expect(space.takeCalls() == [.unmap(address: base + 2 * Self.page, length: Self.page)])
        #expect(region.fault(at: base + 5 * Self.page + 0x30) == .stale(isFirst: true))
        #expect(region.fault(at: base + 2 * Self.page + 0xCC) == .stale(isFirst: false), "the blob's page")
        #expect(
            space.takeCalls() == [
                .map(address: base + 5 * Self.page, length: Self.page),
                .map(address: base + 2 * Self.page, length: Self.page),
            ])
        #expect(region.fault(at: base + 5 * Self.page + 0xCC) == .mapped)
        let scratch = try #require(space.current.mapped[base + 5 * Self.page]?.host)
        #expect(space.current.mapped[base + 2 * Self.page]?.host == scratch && scratch != UInt(bitPattern: memory))
        #expect(region.guestAddress == nil && region.scratchPages == [2 * Self.page, 5 * Self.page])
        #expect(region.scratchFaults == 2 && region.staleFaults == 2 && region.mapped == [2 * Self.page: Self.page])
        #expect(space.current.violations.isEmpty)
    }

    // Past the last place, in the window's other half, outside the window, or before the BAR ever decoded.
    @Test func aFaultOutsideTheLastPlaceMapsNothing() {
        let space = RecordedAddressSpace()
        let region = HostVisibleRegion(size: 64 * Self.page, window: Self.window, space: space.space)
        let base = Self.window.lowerBound
        #expect(region.fault(at: base) == nil && region.state(at: base) == nil, "never placed")
        region.place(at: base)
        region.place(at: nil)
        let outside = [base + 64 * Self.page, base + (4 << 30), base - 1, Self.window.upperBound, UInt64(0x1000_0000)]
        for address in outside {
            #expect(region.fault(at: address) == nil && region.state(at: address) == nil, "\(address)")
        }
        #expect(space.takeCalls().isEmpty && region.scratchFaults == 0)
    }

    // Decoding again at the same place restores its blobs and holes; decoding elsewhere leaves nothing at the last one.
    @Test func placingTheBARAgainDropsTheStaleScratchPages() {
        let space = RecordedAddressSpace()
        let memory = Self.pages(1)
        defer { memory.deallocate() }
        let region = Self.placedWithABlob(space, memory: memory)
        let base = Self.window.lowerBound
        region.place(at: nil)
        _ = region.fault(at: base + 5 * Self.page)
        _ = region.fault(at: base + 2 * Self.page)
        _ = space.takeCalls()
        region.place(at: base)
        #expect(
            space.takeCalls() == [
                .unmap(address: base + 2 * Self.page, length: Self.page),
                .unmap(address: base + 5 * Self.page, length: Self.page),
                .map(address: base + 2 * Self.page, length: Self.page),
            ])
        #expect(region.scratchPages.isEmpty && region.guestAddress == base)
        #expect(region.fault(at: base + 5 * Self.page) == .scratch(isFirst: false), "the hole faults again")
        #expect(region.fault(at: base + 2 * Self.page) == .mapped)
        region.place(at: nil)
        _ = region.fault(at: base + 7 * Self.page)
        _ = space.takeCalls()
        let moved = base + (4 << 30)
        region.place(at: moved)
        #expect(
            space.takeCalls() == [
                .unmap(address: base + 7 * Self.page, length: Self.page),
                .map(address: moved + 2 * Self.page, length: Self.page),
            ])
        #expect(region.scratchPages.isEmpty && region.fault(at: base + 7 * Self.page) == nil)
        #expect(space.current.mapped.keys.sorted() == [moved + 2 * Self.page] && space.current.violations.isEmpty)
    }

    // Straight from decoding or after decoding off, as the region shows nothing there.
    @Test func decodingOutsideTheWindowTakesTheLastPlace() {
        let space = RecordedAddressSpace()
        let memory = Self.pages(1)
        defer { memory.deallocate() }
        let region = Self.placedWithABlob(space, memory: memory)
        let base = Self.window.lowerBound
        let outside = Self.window.upperBound - 32 * Self.page
        region.place(at: nil)
        #expect(region.fault(at: base + 5 * Self.page) == .stale(isFirst: true))
        _ = space.takeCalls()
        region.place(at: outside)
        #expect(space.takeCalls() == [.unmap(address: base + 5 * Self.page, length: Self.page)])
        #expect(region.scratchPages.isEmpty && region.fault(at: base + 5 * Self.page) == nil)
        #expect(
            Self.steady(region.state(at: base + 5 * Self.page))
                == "BAR 2 stopped decoding at 0x200000000 N ms before; the page at offset 0x14000 is a hole; stale "
                + "accesses get no scratch page since the BAR decoding outside the window N ms before")
        region.place(at: base)
        #expect(space.takeCalls() == [.map(address: base + 2 * Self.page, length: Self.page)])
        #expect(region.fault(at: base + 5 * Self.page) == .scratch(isFirst: false))
        _ = space.takeCalls()
        region.place(at: outside)
        #expect(
            space.takeCalls() == [
                .unmap(address: base + 5 * Self.page, length: Self.page),
                .unmap(address: base + 2 * Self.page, length: Self.page),
            ])
        #expect(region.guestAddress == nil && region.fault(at: base + 5 * Self.page) == nil)
        #expect(
            Self.steady(region.state(at: base + 2 * Self.page))?.hasSuffix(
                "is mapped; stale accesses get no scratch page since the BAR decoding outside the window N ms before")
                == true)
        #expect(region.scratchFaults == 2 && region.staleFaults == 1)
        #expect(space.current.mapped.isEmpty && space.current.violations.isEmpty)
    }

    // Each takes the scratch pages until the BAR decodes again, and the state line names which.
    @Test func resetsAndAnotherBARWithdrawTheLastPlace() {
        let space = RecordedAddressSpace()
        let base = Self.window.lowerBound
        let withdrawals: [((HostVisibleRegion) -> Void, String)] = [
            ({ $0.dropScratchPages() }, "the device's reset"),
            ({ $0.withdraw(.conventionalReset) }, "a conventional reset"),
            ({ $0.barsWillDecode([(base + 3 * Self.page, Self.page)]) }, "another BAR decoding there"),
        ]
        for (withdraw, reason) in withdrawals {
            let region = HostVisibleRegion(size: 64 * Self.page, window: Self.window, space: space.space)
            region.place(at: base)
            region.place(at: nil)
            #expect(region.fault(at: base + 3 * Self.page) == .stale(isFirst: true))
            region.barsWillDecode([
                (base + 64 * Self.page, Self.page), (base - Self.page, Self.page), (0xFFFF_FFFF_0000_0000, 4 << 30),
            ])
            #expect(region.scratchPages == [3 * Self.page], "no BAR over the last place")
            _ = space.takeCalls()
            withdraw(region)
            #expect(space.takeCalls() == [.unmap(address: base + 3 * Self.page, length: Self.page)], "\(reason)")
            #expect(region.scratchPages.isEmpty && region.fault(at: base + 3 * Self.page) == nil)
            #expect(
                Self.steady(region.state(at: base + 3 * Self.page + 0xCC))
                    == "BAR 2 stopped decoding at 0x200000000 N ms before; the page at offset 0xc000 is a hole; stale "
                    + "accesses get no scratch page since \(reason) N ms before")
            region.place(at: base)
            #expect(region.fault(at: base + 3 * Self.page) == .scratch(isFirst: false))
            region.place(at: nil)
            #expect(space.current.mapped.isEmpty && space.current.violations.isEmpty)
        }
    }

    // For each page and reason a fault got none, and for the place the BAR moved from.
    @Test func saysWhatTheRegionHoldsWhereAFaultGotNoPage() {
        let space = RecordedAddressSpace()
        let memory = Self.pages(1)
        defer { memory.deallocate() }
        let region = Self.placedWithABlob(space, memory: memory)
        let base = Self.window.lowerBound
        _ = region.fault(at: base + 4 * Self.page)
        #expect(
            Self.steady(region.state(at: base + 4 * Self.page + 8))
                == "BAR 2 decodes at 0x200000000, placed N ms before; the page at offset 0x10000 has a scratch page; a "
                + "translation fault there gets a page")
        #expect(
            Self.steady(region.state(at: base + 2 * Self.page))
                == "BAR 2 decodes at 0x200000000, placed N ms before; the page at offset 0x8000 is mapped; a "
                + "translation fault there gets a page")
        space.update { $0.refusesMaps = true }
        #expect(region.fault(at: base + 9 * Self.page + 0xCC) == nil)
        #expect(
            Self.steady(region.state(at: base + 9 * Self.page + 0xCC))
                == "BAR 2 decodes at 0x200000000, placed N ms before; the page at offset 0x24000 is a hole; "
                + "Hypervisor.framework refused its scratch page: Refused()")
        let moved = base + (4 << 30)
        region.place(at: moved)
        #expect(region.fault(at: base + 4 * Self.page) == nil)
        #expect(
            Self.steady(region.state(at: base + 4 * Self.page))
                == "BAR 2 left 0x200000000 N ms before for 0x300000000, where it decodes; a fault there gets no page")
        #expect(region.fault(at: moved + 2 * Self.page) == nil)
        #expect(
            Self.steady(region.state(at: moved + 2 * Self.page))
                == "BAR 2 decodes at 0x300000000, placed N ms before; the page at offset 0x8000 is mapped but did not "
                + "reach BAR 2's place; Hypervisor.framework refused its scratch page: Refused()")
        region.place(at: nil)
        #expect(region.fault(at: moved + 5 * Self.page) == nil)
        #expect(
            Self.steady(region.state(at: moved + 5 * Self.page))
                == "BAR 2 stopped decoding at 0x300000000 N ms before; the page at offset 0x14000 is a hole; "
                + "Hypervisor.framework refused its scratch page: Refused()")
        region.withdraw(.deviceReset)
        #expect(
            Self.steady(region.state(at: moved + 2 * Self.page))
                == "BAR 2 stopped decoding at 0x300000000 N ms before; the page at offset 0x8000 is mapped; stale "
                + "accesses get no scratch page since the device's reset N ms before")
        #expect(
            Self.steady(region.state(at: base + 2 * Self.page))
                == "BAR 2 left 0x200000000 N ms before for 0x300000000, where it stopped decoding; a fault there gets "
                + "no page")
        #expect(region.state(at: base - Self.page) == nil && region.state(at: moved + (4 << 30)) == nil)
        #expect(region.scratchFaults == 1 && space.current.violations.isEmpty)
    }

    // Through the device, with the driver's reset and a conventional reset.
    @Test func theDevicesResetsWithdrawTheLastPlace() throws {
        let harness = try AcceleratedGPUHarness()
        defer { harness.device.stop() }
        harness.start()
        let base = harness.window.lowerBound
        harness.placeRegion(at: base)
        let region = try #require(harness.device.hostVisible)
        harness.device.writeConfiguration(0b100, at: 0x04, width: 2)
        #expect(region.fault(at: base + Self.page) == .stale(isFirst: true))
        harness.driver.setCommon(0x14, 0, width: 1)
        harness.device.finishWork()
        #expect(region.scratchPages.isEmpty && harness.space.current.mapped.isEmpty)
        #expect(region.fault(at: base + Self.page) == nil)
        #expect(Self.steady(region.state(at: base))?.hasSuffix("since the device's reset N ms before") == true)
        harness.device.writeConfiguration(0b110, at: 0x04, width: 2)
        harness.device.writeConfiguration(0b100, at: 0x04, width: 2)
        #expect(region.fault(at: base + Self.page) == .stale(isFirst: false))
        harness.device.reset()
        harness.device.finishWork()
        #expect(region.scratchPages.isEmpty && harness.space.current.mapped.isEmpty)
        #expect(region.fault(at: base + Self.page) == nil)
        #expect(Self.steady(region.state(at: base))?.hasSuffix("since a conventional reset N ms before") == true)
        #expect(region.scratchFaults == 2 && region.staleFaults == 2 && harness.space.current.violations.isEmpty)
    }

    // Through the bus: only once that BAR decodes, and before any access reaches it there.
    @Test func anotherFunctionsBAROverTheLastPlaceTakesIt() throws {
        let harness = try AcceleratedGPUHarness()
        defer { harness.device.stop() }
        let other = PCIExpressTests.PowerFunction()
        let host = PCIHost(devices: [2: harness.device, 3: other])
        let gpu: UInt64 = 2 << 15
        let function: UInt64 = 3 << 15
        let base = harness.window.lowerBound
        host.write(base & 0xFFFF_FFFF, at: gpu + 0x18, width: 4)
        host.write(base >> 32, at: gpu + 0x1C, width: 4)
        host.write(0b110, at: gpu + 0x04, width: 2)
        let region = try #require(harness.device.hostVisible)
        #expect(region.guestAddress == base)
        host.write(0b100, at: gpu + 0x04, width: 2)
        #expect(region.guestAddress == nil)
        #expect(region.fault(at: base + 3 * Self.page + 0xCC) == .stale(isFirst: true))
        func placeOther(at address: UInt64) {
            host.write(0b100, at: function + 0x04, width: 2)
            host.write(address & 0xFFFF_FFFF, at: function + 0x10, width: 4)
            host.write(address >> 32, at: function + 0x14, width: 4)
        }
        placeOther(at: base + (4 << 30))
        host.write(0b110, at: function + 0x04, width: 2)
        #expect(region.scratchPages == [3 * Self.page], "elsewhere in the window")
        placeOther(at: base + 3 * Self.page)
        #expect(region.scratchPages == [3 * Self.page], "placed there, but not decoding")
        host.write(0b110, at: function + 0x04, width: 2)
        #expect(region.scratchPages.isEmpty && harness.space.current.mapped.isEmpty)
        #expect(host.target(base + 3 * Self.page + 0xCC)?.0 === other)
        #expect(region.fault(at: base + 3 * Self.page + 0xCC) == nil && region.fault(at: base + 9 * Self.page) == nil)
        #expect(harness.space.current.violations.isEmpty)
    }
}
