import Foundation
import OSMatesDomain
import OSMatesGPU
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesHypervisor

typealias VirglRequests = VirtioGPURequests

// Requests as Linux's virtio_gpu writes them.
extension VirtioGPURequests {
    static func contextCreate(_ id: UInt32, capset: UInt32) -> [UInt8] {
        let name = Array("test".utf8)
        return header(0x0200, context: id) + words(UInt32(name.count), capset) + name
            + [UInt8](repeating: 0, count: 64 - name.count)
    }

    // Host memory of the context's, mappable.
    static func createBlob(_ id: UInt32, size: UInt64, context: UInt32 = 1) -> [UInt8] {
        header(0x010C, context: context) + words(id, 2, 1, 0) + bytes(UInt64(id)) + bytes(size)
    }

    static func mapBlob(_ id: UInt32, at offset: UInt64) -> [UInt8] {
        header(0x0208) + words(id, 0) + bytes(offset)
    }

    static func unmapBlob(_ id: UInt32) -> [UInt8] {
        header(0x0209) + words(id, 0)
    }

    static func type(of reply: Data?) -> UInt32? {
        guard let reply, reply.count >= 4 else { return nil }
        return reply.le(UInt32.self, at: 0)
    }
}

// The accelerated GPU on a renderer that records what it is asked, driven as Linux's virtio_gpu drives it, with the
// host-visible region's pages in a recorded address space.
final class AcceleratedGPUHarness {
    static let features = UInt64(GPUFeatures.offered.rawValue) | VirtioPCIFunction.version1
    static let display = DisplaySpec(width: 1280, height: 800)

    struct NoEDID: Error {}

    let driver = VirtioDriver()
    let renderer = FakeGPURenderer()
    let space: RecordedAddressSpace
    let window = MemoryMap.highPCIMemory(memorySize: 1 << 30)
    let device: AcceleratedVirtioGPU
    let venusDrivers = Locked<[Bool]>([])
    // What the device returned and nobody took yet, by queue and head.
    private var returned: [Int: [UInt16: Int]] = [:]

    // `page` is the VM's stage 2 page, by default the engine's for a guest whose machine records nothing: 4 KiB for
    // Windows, the Mac's 16 KiB for Linux. A Windows guest has BAR 0's framebuffer when `framebuffer`. Each driver that
    // can have Venus contexts says whether it took blob alignment to `venusDrivers`.
    init(
        displays: Int = 1, hostVisible: Bool = true, system: GuestOperatingSystem = .linux, page: UInt64? = nil,
        framebuffer: Bool = false
    ) throws {
        let page = page ?? (system == .windows ? 4096 : 16384)
        space = RecordedAddressSpace(page: page)
        renderer.update { $0.capsets[4] = (0, 160) }
        guard let initial = AcceleratedVirtioGPU.displays(Self.display, count: displays, system: system) else {
            throw NoEDID()
        }
        let gpu = VirglGPU(displays: initial, hostVisible: hostVisible)
        let renderer = renderer
        try gpu.start { renderer }
        let sender = driver.interruptSender
        device = AcceleratedVirtioGPU(
            memory: driver.memory, ram: driver, gpu: gpu, display: Self.display, system: system,
            hostVisible: hostVisible ? HostVisibleRegion(window: window, page: page, space: space.space) : nil,
            framebuffer: framebuffer
                ? AcceleratedVirtioGPU.framebuffer(window: window, page: page, space: space.space) : nil,
            venusDriverReady: { [venusDrivers] taken in venusDrivers.withLock { $0.append(taken) } },
            interruptLine: sender.line, sendMessage: sender.message)
        driver.attach(device)
    }

    func start(features: UInt64 = features, vectors: Bool = true) {
        driver.start(features: features, queueSizes: [64, 16], vectors: vectors)
    }

    // The request with room for its reply, notified; the head of its chain.
    @discardableResult
    func post(_ request: [UInt8], on queue: Int = 0, room: Int = 1056) -> (head: UInt16, reply: VirtioDriver.Buffer) {
        let reply = driver.room(room)
        let head = driver.post(on: queue, readable: [driver.buffer(request)], writable: room > 0 ? [reply] : [])
        driver.notify(queue)
        return (head, reply)
    }

    // The reply once the device returned the chain; nil when it did not within `limit`.
    func send(_ request: [UInt8], on queue: Int = 0, room: Int = 1056) -> Data? {
        let posted = post(request, on: queue, room: room)
        return written(posted.head, on: queue).map { Data(driver.read(posted.reply, count: $0)) }
    }

    func written(_ head: UInt16, on queue: Int, within limit: Duration = .seconds(10)) -> Int? {
        let deadline = ContinuousClock.now + limit
        while true {
            device.finishWork()
            for entry in driver.used(on: queue) {
                returned[queue, default: [:]][entry.head] = entry.written
            }
            if let written = returned[queue]?.removeValue(forKey: head) { return written }
            guard ContinuousClock.now < deadline else { return nil }
            Thread.sleep(forTimeInterval: 0.001)
        }
    }

    func type(_ request: [UInt8], on queue: Int = 0) -> UInt32? {
        VirglRequests.type(of: send(request, on: queue))
    }

    // BAR 2's two registers, as firmware or Linux writes them.
    func placeRegion(at address: UInt64) {
        device.writeConfiguration(address & 0xFFFF_FFFF, at: 0x18, width: 4)
        device.writeConfiguration(address >> 32, at: 0x1C, width: 4)
    }

    // The MSI-X capability's Table Offset/Table BIR.
    var messageTable: UInt64? {
        var offset = Int(device.readConfiguration(at: 0x34, width: 1))
        while offset != 0 {
            if device.readConfiguration(at: offset, width: 1) == 0x11 {
                return device.readConfiguration(at: offset + 4, width: 4)
            }
            offset = Int(device.readConfiguration(at: offset + 1, width: 1))
        }
        return nil
    }

    // VIRTIO_PCI_CAP_PCI_CFG's window: its bar, offset, length and data fields, from the bar on.
    var pciAccessWindow: Int? {
        var offset = Int(device.readConfiguration(at: 0x34, width: 1))
        while offset != 0 {
            if device.readConfiguration(at: offset, width: 1) == 0x09,
                device.readConfiguration(at: offset + 3, width: 1) == 5
            {
                return offset + 4
            }
            offset = Int(device.readConfiguration(at: offset + 1, width: 1))
        }
        return nil
    }

    // The vendor capabilities' bytes, by cfg_type.
    var virtioCapabilities: [UInt8: [UInt8]] {
        var found: [UInt8: [UInt8]] = [:]
        var offset = Int(device.readConfiguration(at: 0x34, width: 1))
        while offset != 0 {
            let length = Int(device.readConfiguration(at: offset + 2, width: 1))
            let bytes = (0..<max(length, 2)).map { UInt8(device.readConfiguration(at: offset + $0, width: 1)) }
            if bytes[0] == 0x09 {
                found[bytes[3]] = bytes
            }
            offset = Int(bytes[1])
        }
        return found
    }
}

typealias V = VirglRequests

// ADR-0193: the engine's 3D PCI function, as a driver negotiates it and sends it requests.
@Suite(.timeLimit(.minutes(1))) struct AcceleratedVirtioGPUTests {
    @Test func isAVirtioGPUWithVirglEDIDBlobsAndContextInit() throws {
        let harness = try AcceleratedGPUHarness()
        defer { harness.device.stop() }
        let device = harness.device
        #expect(device.readConfiguration(at: 0x00, width: 4) == 0x1050_1AF4)
        #expect(device.readConfiguration(at: 0x08, width: 4) == 0x03_0000_02, "VGA for Linux; revision 2")
        #expect(device.readConfiguration(at: 0x2C, width: 4) == 0x1101_1AF4)
        // VIRGL, EDID, RESOURCE_BLOB, CONTEXT_INIT and BLOB_ALIGNMENT, beside the transport's; no RESOURCE_UUID.
        #expect(
            harness.driver.offeredFeatures
                == 0b11_1011 | VirtioPCIFunction.version1 | VirtioPCIFunction.indirectDescriptors
                | VirtioPCIFunction.eventIndex)
        // events_read, events_clear, one scanout, VIRGL, VIRGL2 and VENUS, blobs on the VM's pages, the Mac's 16 KiB.
        #expect((0..<5).map { harness.driver.configuration(UInt64($0 * 4), width: 4) } == [0, 0, 1, 3, 16384])
    }

    // The signed Windows 3D driver hands BAR 0's start to Windows' basic display as the framebuffer when it stops, and
    // another driver maps only BARs of 32 KiB or less, so a Windows guest's BAR 0 is all memory and the structures and
    // the MSI-X table have BAR 4, 32 KiB at its start, where the capabilities point.
    @Test func givesAWindowsGuestBAR0AsFramebufferMemoryAndTheStructuresABAROfTheirOwn() throws {
        let harness = try AcceleratedGPUHarness(system: .windows, framebuffer: true)
        defer { harness.device.stop() }
        let device = harness.device
        let size = AcceleratedVirtioGPU.barSize
        #expect(size == 64 << 20)
        #expect(device.framebuffer?.size == size)
        #expect(
            device.barSizes.sorted { $0.index < $1.index }.map { [$0.index, Int($0.size)] } == [
                [0, 64 << 20], [2, 4 << 30], [4, 0x8000],
            ])
        #expect(harness.driver.structuresBAR == 4 && harness.driver.structures == 0)
        #expect(harness.virtioCapabilities.filter { (1...4).contains($0.key) }.allSatisfy { $0.value[4] == 4 })
        #expect(harness.virtioCapabilities[8]?[4] == 2, "the region stays in BAR 2")
        #expect(harness.messageTable == 0x4000 | 4, "the MSI-X table in BAR 4, after the structures")
        harness.start()
        #expect(harness.driver.configuration(16, width: 4) == 4096, "blob_alignment, read in BAR 4")
        // A store anywhere in BAR 0 while its memory is not mapped there reaches no register.
        for offset: UInt64 in [0, 0x14, size - 0x8000 + 0x14] {
            device.writeBAR(0, 0, at: offset, width: 1)
            #expect(device.readBAR(0, at: offset, width: 1) == 0)
        }
        #expect(harness.driver.common(0x14, width: 1) == 15, "the device status keeps DRIVER_OK")

        // VIRTIO_PCI_CAP_PCI_CFG's window reaches the structures through BAR 4 alone.
        let access = try #require(harness.pciAccessWindow)
        device.writeConfiguration(0, at: access, width: 1)
        device.writeConfiguration(0x14, at: access + 4, width: 4)
        device.writeConfiguration(1, at: access + 8, width: 4)
        #expect(device.readConfiguration(at: access + 12, width: 1) == 0, "BAR 0 through the window")
        device.writeConfiguration(4, at: access, width: 1)
        #expect(device.readConfiguration(at: access + 12, width: 1) == 15, "the device status through BAR 4")

        // BAR 0 in the high window gets the memory, all 64 MiB, which leaves when decoding stops; a stale access gets a
        // scratch page.
        let place = harness.window.lowerBound + (4 << 30)
        _ = harness.space.takeCalls()
        device.writeConfiguration(place & 0xFFFF_FFFF, at: 0x10, width: 4)
        device.writeConfiguration(place >> 32, at: 0x14, width: 4)
        #expect(harness.space.takeCalls() == [.map(address: place, length: size)])
        device.writeConfiguration(0b100, at: 0x04, width: 2)
        #expect(harness.space.takeCalls() == [.unmap(address: place, length: size)])
        #expect(device.framebuffer?.fault(at: place + size - 0x10) == .stale(isFirst: true))
        #expect(harness.space.takeCalls() == [.map(address: place + size - 4096, length: 4096)])
        #expect(harness.space.current.violations.isEmpty)
    }

    // Linux keeps the structures at BAR 0's start and has no framebuffer memory.
    @Test func keepsALinuxGuestsStructuresAtBAR0sStart() throws {
        let harness = try AcceleratedGPUHarness()
        defer { harness.device.stop() }
        #expect(harness.device.framebuffer == nil)
        #expect(harness.driver.structuresBAR == 0 && harness.driver.structures == 0)
        #expect(harness.messageTable == 0x4000)
        #expect(harness.device.barSizes.map(\.index).sorted() == [0, 2])
    }

    // blob_alignment tells the VM's page where the GPU has the region: 4 KiB for Windows and for a Linux guest whose
    // driver needs them, the Mac's 16 KiB for any other. Without the region it tells the Mac's.
    @Test func tellsTheRegionsPageAsTheBlobAlignment() throws {
        let cases: [(GuestOperatingSystem, UInt64?, UInt64)] = [
            (.linux, nil, 16384), (.linux, 4096, 4096), (.windows, nil, 4096),
        ]
        for (system, page, told) in cases {
            let with = try AcceleratedGPUHarness(system: system, page: page)
            defer { with.device.stop() }
            #expect(with.space.page == told && with.driver.configuration(16, width: 4) == told, "\(system)")
            let without = try AcceleratedGPUHarness(hostVisible: false, system: system, page: page)
            defer { without.device.stop() }
            #expect(without.driver.configuration(16, width: 4) == 16384, "\(system)")
        }
    }

    // The accelerated GPU is the 2D GPU's model, VIRTIO's 1af4:1050 with OSMates' subsystem, at a revision of its own,
    // for every guest; the 2D GPU stays at revision 1 (ADR-0057, amendment of 2026-11-14).
    @Test func hasARevisionOfItsOwnForEveryGuest() throws {
        for (system, classCode) in [(GuestOperatingSystem.linux, UInt64(0x03_0000)), (.windows, 0x03_8000)] {
            let harness = try AcceleratedGPUHarness(system: system)
            defer { harness.device.stop() }
            let device = harness.device
            #expect(device.readConfiguration(at: 0x00, width: 4) == 0x1050_1AF4, "\(system)")
            #expect(device.readConfiguration(at: 0x08, width: 4) == classCode << 8 | 2, "\(system)")
            #expect(device.readConfiguration(at: 0x2C, width: 4) == 0x1101_1AF4, "\(system)")
        }
        let driver = VirtioDriver()
        let twoD = VirtioGPU(
            memory: driver.memory, width: 1280, height: 800, system: .windows, interruptLine: { _ in },
            sendMessage: { _, _ in })
        #expect(twoD.readConfiguration(at: 0x00, width: 4) == 0x1050_1AF4)
        #expect(twoD.readConfiguration(at: 0x08, width: 4) == 0x03_8000_01)
        #expect(twoD.readConfiguration(at: 0x2C, width: 4) == 0x1101_1AF4)
        #expect(DeviceIdentifiers.acceleratedGPURevision == 2)
    }

    // The features the driver took decide what the guest may ask. Venus needs blobs and context init, and on the Mac's
    // 16 KiB pages blob alignment; on 4 KiB pages a driver without it, as Debian 13's Linux 6.12, gets it too.
    @Test(arguments: [16384, 4096] as [UInt64]) func takesTheFeaturesTheDriverNegotiated(_ page: UInt64) throws {
        let harness = try AcceleratedGPUHarness(page: page)
        defer { harness.device.stop() }
        harness.start(features: VirtioPCIFunction.version1)
        #expect(harness.type(V.header(0x0108) + V.words(0, 0)) == 0x1200, "no VIRGL, no capability sets")
        #expect(harness.type(V.contextCreate(1, capset: 0)) == 0x1200)
        harness.start()
        let capset = try #require(harness.send(V.header(0x0108) + V.words(2, 0)))
        #expect(V.type(of: capset) == 0x1102 && capset.le(UInt32.self, at: 24) == 4, "VENUS is the third")
        #expect(harness.type(V.contextCreate(1, capset: 4)) == 0x1100)
        #expect(harness.renderer.current.contextCapsets[1] == 4)
        let unaligned = UInt64(GPUFeatures([.virgl, .edid, .resourceBlob, .contextInit]).rawValue)
        harness.start(features: unaligned | VirtioPCIFunction.version1)
        let small = page == 4096
        #expect(harness.type(V.contextCreate(2, capset: 4)) == (small ? 0x1100 : 0x1205), "without blob alignment")
        #expect(harness.renderer.current.contextCapsets == (small ? [2: 4] : [:]))
        let blobless = UInt64(GPUFeatures([.virgl, .edid, .contextInit]).rawValue)
        harness.start(features: blobless | VirtioPCIFunction.version1)
        #expect(harness.type(V.contextCreate(3, capset: 4)) == 0x1205, "a driver without blobs")
        #expect(harness.renderer.current.contextCapsets.isEmpty)
    }

    // A driver that took blobs and context init where the device offers Venus says whether it took blob alignment, which
    // decides its machine's pages (ADR-0193 point 7); the firmware's driver, one without blobs and a device without
    // Venus say nothing.
    @Test func tellsWhetherAVenusDriverTookBlobAlignment() throws {
        let harness = try AcceleratedGPUHarness()
        defer { harness.device.stop() }
        let blobless = UInt64(GPUFeatures([.virgl, .edid, .contextInit]).rawValue)
        harness.start(features: VirtioPCIFunction.version1)
        harness.start(features: blobless | VirtioPCIFunction.version1)
        #expect(harness.venusDrivers.value.isEmpty)
        harness.start()
        let unaligned = UInt64(GPUFeatures([.virgl, .edid, .resourceBlob, .contextInit]).rawValue)
        harness.start(features: unaligned | VirtioPCIFunction.version1)
        #expect(harness.venusDrivers.value == [true, false])
        let without = try AcceleratedGPUHarness(hostVisible: false)
        defer { without.device.stop() }
        without.start(features: unaligned | VirtioPCIFunction.version1)
        #expect(without.venusDrivers.value.isEmpty, "no region, no Venus")
    }

    // Each queue's requests reach the renderer with their backing in guest RAM; replies fit the room given.
    @Test func handsTheQueuesToTheRenderer() throws {
        let harness = try AcceleratedGPUHarness()
        defer { harness.device.stop() }
        harness.start()
        let info = try #require(harness.send(V.header(0x0100)))
        #expect(V.type(of: info) == 0x1101 && info.count == 408)
        #expect(Array(info[24..<48]) == V.words(0, 0, 1280, 800, 1, 0))
        #expect(harness.type(V.header(0x0101) + V.words(1, 2, 64, 32)) == 0x1100)
        let page = harness.driver.allocate(8192)
        #expect(harness.type(V.header(0x0106) + V.words(1, 1) + V.bytes(page) + V.words(8192, 0)) == 0x1100)
        #expect(harness.renderer.current.backings[1] == [8192])
        #expect(harness.type(V.header(0x0101) + V.words(2, 2, 64, 32)) == 0x1100)
        #expect(
            harness.type(V.header(0x0106) + V.words(2, 1) + V.bytes(UInt64(0x9000_0000)) + V.words(4096, 0))
                == 0x1205, "a backing outside RAM")
        let cursor = harness.post(V.header(0x0301) + V.words(0, 1, 1, 0, 0, 0, 0, 0), on: 1, room: 0)
        #expect(harness.written(cursor.head, on: 1) == 0, "Linux gives cursor requests no room")
        // Shorter than a header: refused without claiming the fence.
        let short = try #require(harness.send(Array(V.header(0x0100, fence: 3).prefix(23))))
        #expect(short == Data(V.words(0x1200, 0, 0, 0, 0, 0)))
        #expect(harness.renderer.current.violations.isEmpty)
    }

    // A fenced request's chain comes back once the renderer signalled its fence, which its polling does.
    @Test func returnsAFencedReplyOnceItsFenceIsSignalled() throws {
        let harness = try AcceleratedGPUHarness()
        defer { harness.device.stop() }
        harness.start()
        #expect(harness.type(V.contextCreate(1, capset: 2)) == 0x1100)
        let submit = harness.post(V.header(0x0207, fence: 7, context: 1) + V.words(4, 0) + V.words(0))
        #expect(harness.written(submit.head, on: 0, within: .milliseconds(50)) == nil, "the fence waits")
        harness.renderer.update { $0.signalsOnPoll = true }
        #expect(harness.written(submit.head, on: 0) == 24)
        let reply = Data(harness.driver.read(submit.reply, count: 24))
        #expect(reply.le(UInt32.self, at: 0) == 0x1100 && reply.le(UInt32.self, at: 4) & 1 == 1)
        #expect(reply.le(UInt64.self, at: 8) == 7)
    }

    // A Venus context's fence on its ring comes back through the device's queue once the render server signals that
    // ring, which the renderer's polling reads (ADR-0166, ADR-0193).
    @Test func returnsARingsFenceOnceTheRingSignalsIt() throws {
        let harness = try AcceleratedGPUHarness()
        defer { harness.device.stop() }
        harness.start()
        #expect(harness.type(V.contextCreate(1, capset: 4)) == 0x1100)
        #expect(harness.renderer.current.contextCapsets[1] == 4)
        // VIRTIO_GPU_FLAG_FENCE and VIRTIO_GPU_FLAG_INFO_RING_IDX, fence 5 on ring 1 of context 1.
        let header = V.words(0x0207, 3) + V.bytes(UInt64(5)) + V.words(1) + [1, 0, 0, 0]
        let submit = harness.post(header + V.words(4, 0) + V.words(0))
        #expect(harness.written(submit.head, on: 0, within: .milliseconds(50)) == nil, "the ring has not signalled")
        #expect(harness.renderer.current.contextFences.map { $0.fence } == [5])
        harness.renderer.update { $0.signalsRingsOnPoll = true }
        #expect(harness.written(submit.head, on: 0) == 24)
        let reply = Data(harness.driver.read(submit.reply, count: 24))
        #expect(reply.le(UInt32.self, at: 0) == 0x1100 && reply.le(UInt32.self, at: 4) & 1 == 1)
        #expect(reply.le(UInt64.self, at: 8) == 5 && reply.le(UInt32.self, at: 16) == 1)
    }

    // What a driver reset leaves waiting never lands in memory the driver took back.
    @Test func aResetDropsTheRepliesItWaitsFor() throws {
        let harness = try AcceleratedGPUHarness()
        defer { harness.device.stop() }
        harness.start()
        #expect(harness.type(V.contextCreate(1, capset: 2)) == 0x1100)
        let submit = harness.post(V.header(0x0207, fence: 9, context: 1) + V.words(4, 0) + V.words(0))
        let resets = harness.renderer.current.resets
        harness.driver.setCommon(0x14, 0, width: 1)
        #expect(harness.renderer.current.resets == resets + 1 && harness.renderer.current.contexts.isEmpty)
        harness.renderer.update { $0.signalsOnPoll = true }
        #expect(harness.written(submit.head, on: 0, within: .milliseconds(100)) == nil)
        harness.start()
        #expect(harness.type(V.header(0x0100)) == 0x1101)
    }

    // ADR-0044: the host's new size reaches the renderer before the event the driver reads it after, and a change is
    // acknowledged once GET_DISPLAY_INFO answered it and the driver cleared the event, in either order.
    @Test func tellsANewSizeThroughTheDisplayEvent() throws {
        let harness = try AcceleratedGPUHarness()
        defer { harness.device.stop() }
        harness.start()
        let device = harness.device
        let size = DisplaySpec(width: 1920, height: 1200)
        let first = device.setPreferredSize(size, scanout: 0)
        #expect(first.state == .announced && harness.driver.configuration(0, width: 4) == 1)
        #expect(harness.driver.messages.contains(100), "the configuration vector's message")
        let info = try #require(harness.send(V.header(0x0100)))
        #expect(Array(info[24..<48]) == V.words(0, 0, 1920, 1200, 1, 0))
        #expect(device.state(ofChange: first.number) == .announced)
        harness.driver.setCommon(0x2004, 1)
        #expect(device.state(ofChange: first.number) == .acknowledged && harness.driver.configuration(0, width: 4) == 0)
        let edid = try #require(AcceleratedVirtioGPU.edid(of: size, system: .linux))
        let told = try #require(harness.send(V.header(0x010A) + V.words(0, 0)))
        #expect(Array(told[32..<(32 + edid.bytes.count)]) == edid.bytes)
        #expect(device.setPreferredSize(size, scanout: 0).state == .acknowledged, "the size it has")
        let second = device.setPreferredSize(DisplaySpec(width: 1440, height: 900), scanout: 0)
        harness.driver.setCommon(0x2004, 1)
        #expect(device.state(ofChange: second.number) == .announced, "cleared before the read")
        _ = harness.send(V.header(0x0100))
        #expect(device.state(ofChange: second.number) == .acknowledged)
        #expect(device.setPreferredSize(DisplaySpec(width: 1440, height: 900), scanout: 1).state.isFailed)
        #expect(device.setPreferredSize(DisplaySpec(width: 100, height: 100), scanout: 0).state.isFailed)
    }

    @Test func waitsForTheNextDriverWithoutMSIX() throws {
        let harness = try AcceleratedGPUHarness()
        defer { harness.device.stop() }
        #expect(
            harness.device.setPreferredSize(DisplaySpec(width: 1920, height: 1200), scanout: 0).state
                == .pending("the display driver has not started"))
        harness.start(vectors: false)
        #expect(
            harness.device.setPreferredSize(DisplaySpec(width: 1600, height: 900), scanout: 0).state
                == .pending("the display driver does not use MSI-X"))
        let change = harness.device.setPreferredSize(DisplaySpec(width: 1680, height: 1050), scanout: 0)
        harness.driver.setCommon(0x14, 0, width: 1)
        #expect(harness.device.state(ofChange: change.number) == .pending("the display driver does not use MSI-X"))
    }

    // A Windows 3D driver that asks for line-based interrupts reads the ISR status, and takes a change through it.
    @Test func tellsANewSizeThroughINTx() throws {
        let harness = try AcceleratedGPUHarness(system: .windows)
        defer { harness.device.stop() }
        harness.start(vectors: false)
        _ = harness.driver.interruptStatus()
        let change = harness.device.setPreferredSize(DisplaySpec(width: 1920, height: 1200), scanout: 0)
        #expect(change.state == .announced && harness.driver.line)
        #expect(harness.driver.interruptStatus() == 2 && !harness.driver.line)
        #expect(harness.driver.configuration(0, width: 4) == 1)
        let info = try #require(harness.send(V.header(0x0100)))
        #expect(Array(info[24..<48]) == V.words(0, 0, 1920, 1200, 1, 0))
        harness.driver.setCommon(0x2004, 1)
        #expect(harness.device.state(ofChange: change.number) == .acknowledged)
        harness.driver.setCommon(0x14, 0, width: 1)
        harness.start(vectors: false)
        #expect(
            harness.device.setPreferredSize(DisplaySpec(width: 1600, height: 900), scanout: 0).state
                == .pending("the display driver does not use MSI-X"), "a reset driver read no ISR status yet")
    }

    // ADR-0188 with 3D on: every display a scanout, each sized on its own.
    @Test func keepsSeveralScanouts() throws {
        let harness = try AcceleratedGPUHarness(displays: 2)
        defer { harness.device.stop() }
        harness.start()
        #expect(harness.driver.configuration(8, width: 4) == 2)
        let change = harness.device.setPreferredSize(DisplaySpec(width: 1920, height: 1080), scanout: 1)
        let info = try #require(harness.send(V.header(0x0100)))
        #expect(Array(info[24..<72]) == V.words(0, 0, 1280, 800, 1, 0) + V.words(1280, 0, 1920, 1080, 1, 0))
        harness.driver.setCommon(0x2004, 1)
        #expect(harness.device.state(ofChange: change.number) == .acknowledged)
        #expect(harness.device.scanouts.map(\.index) == [0, 1])
        #expect(harness.type(V.header(0x010A) + V.words(2, 0)) == 0x1202)
    }

    // Where Capture Pointer's end puts the Mac's pointer: the cursor's spot on its scanout, kept inside it. Each
    // scanout has its own cursor (ADR-0226).
    @Test func pointsWhereTheGuestsCursorIs() throws {
        let harness = try AcceleratedGPUHarness(displays: 2)
        defer { harness.device.stop() }
        harness.start()
        #expect(harness.type(V.header(0x0101) + V.words(1, 2, 640, 400)) == 0x1100)
        #expect(harness.type(V.header(0x0101) + V.words(2, 1, 64, 64)) == 0x1100)
        #expect(harness.type(V.header(0x0103) + V.words(0, 0, 640, 400, 0, 1)) == 0x1100)
        #expect(harness.device.pointer(onScanout: 0) == nil)
        #expect(harness.type(V.header(0x0300) + V.words(0, 10, 20, 0, 2, 4, 6, 0), on: 1) == 0x1100)
        #expect(harness.device.pointer(onScanout: 0).map { [$0.x, $0.y] } == [14, 26])
        #expect(harness.type(V.header(0x0301) + V.words(0, 700, 500, 0, 0, 0, 0, 0), on: 1) == 0x1100)
        #expect(harness.device.pointer(onScanout: 0).map { [$0.x, $0.y] } == [639, 399])
        #expect(harness.type(V.header(0x0301) + V.words(1, 5, 5, 0, 0, 0, 0, 0), on: 1) == 0x1100)
        #expect(harness.device.pointer(onScanout: 0).map { [$0.x, $0.y] } == [639, 399], "scanout 1 has its own")
        #expect(harness.device.pointer(onScanout: 1) == nil)
    }

    // virglrenderer keeps the state a driver gave it, which nothing saves (ADR-0157 point 6). A device whose renderer
    // holds nothing of the guest's saves, set up or reset: its transport, the displays, BAR 0's memory and the place
    // BAR 0 stopped decoding at come back into a new device, whose BAR 0 gets the memory again where it decodes
    // (ADR-0248).
    @Test func savesOnlyWhatTheRendererDoesNotHold() throws {
        let harness = try AcceleratedGPUHarness(system: .windows, framebuffer: true)
        defer { harness.device.stop() }
        let device = harness.device
        let place = harness.window.lowerBound + (4 << 30)
        device.writeConfiguration(place & 0xFFFF_FFFF, at: 0x10, width: 4)
        device.writeConfiguration(place >> 32, at: 0x14, width: 4)
        let host = try #require(harness.space.current.mapped[place]?.host)
        try #require(UnsafeMutableRawPointer(bitPattern: host)).storeBytes(
            of: 0x1122_3344, toByteOffset: 0x5004, as: UInt32.self)
        harness.start()
        #expect(harness.type(V.contextCreate(1, capset: 1)) == 0x1100)
        #expect(harness.type(V.header(0x0101) + V.words(1, 2, 640, 400)) == 0x1100)
        #expect(!device.holdsNoContext)
        #expect(throws: HypervisorError.snapshotFailed(AcceleratedGraphics.gpuInUse)) { try device.capture() }
        // A driver that Windows stopped destroyed its contexts and keeps its own resource; the device stays set up.
        #expect(harness.type(V.header(0x0201, context: 1)) == 0x1100)
        #expect(device.holdsNoContext)
        let setUp = try device.capture()
        guard case .acceleratedGPU(let setUpState) = setUp else {
            Issue.record("\(setUp.kind)")
            return
        }
        #expect(setUpState.transport.status == 15)
        let other = try AcceleratedGPUHarness(system: .windows, framebuffer: true)
        defer { other.device.stop() }
        try other.device.restore(setUp)
        #expect(other.device.holdsNoContext)
        #expect(try other.device.capture() == setUp)

        let retina = DisplaySpec(width: 2880, height: 1800, scale: 2)
        _ = device.setPreferredSize(retina, scanout: 0)
        harness.driver.setCommon(0x14, 0, width: 1)
        device.writeConfiguration(0b100, at: 0x04, width: 2)
        let saved = try device.capture()
        guard case .acceleratedGPU(let state) = saved else {
            Issue.record("\(saved.kind)")
            return
        }
        #expect(state.transport.status == 0)
        #expect(
            state.displays.map { [$0.preferredWidth, $0.preferredHeight, $0.preferredScale] } == [[2880, 1800, 2]])
        #expect(state.framebuffer == HostVisibleRegion.SavedPlace(address: place, withdrawn: nil))
        #expect(state.hostVisible == nil, "BAR 2 never decoded in the window")
        #expect(state.framebufferPages.map(\.offset) == [0x5000])

        let restored = try AcceleratedGPUHarness(system: .windows, framebuffer: true)
        defer { restored.device.stop() }
        _ = restored.space.takeCalls()
        try restored.device.restore(saved)
        #expect(try restored.device.capture() == saved)
        #expect(restored.space.takeCalls().isEmpty, "BAR 0 does not decode")
        #expect(restored.device.framebuffer?.fault(at: place + 0x10) == .stale(isFirst: true))
        restored.device.writeConfiguration(0b110, at: 0x04, width: 2)
        let back = try #require(restored.space.current.mapped[place]?.host)
        #expect(
            try #require(UnsafeMutableRawPointer(bitPattern: back)).load(fromByteOffset: 0x5004, as: UInt32.self)
                == 0x1122_3344)
        restored.driver.takeUp(restored.device)
        restored.start()
        #expect(restored.driver.common(0x14, width: 1) == 15, "a driver starts the restored device")
    }

    @Test func restoresNoStateItCannotHave() throws {
        let harness = try AcceleratedGPUHarness(system: .windows, framebuffer: true)
        defer { harness.device.stop() }
        guard case .acceleratedGPU(let state) = try harness.device.capture() else {
            Issue.record("no state")
            return
        }
        #expect(throws: HypervisorError.self) { try harness.device.restore(.stateless) }
        var twice = state
        twice.framebufferPages = [
            .init(offset: 0, bytes: Data(count: 4096)), .init(offset: 0, bytes: Data(count: 4096)),
        ]
        var short = state
        short.framebufferPages = [.init(offset: 4096, bytes: Data(count: 16))]
        var outside = state
        outside.framebufferPages = [.init(offset: 64 << 20, bytes: Data(count: 4096))]
        var noEDID = state
        noEDID.displays[0].preferredScale = 3
        var placed = state
        placed.framebuffer = HostVisibleRegion.SavedPlace(address: 0x1000_0000, withdrawn: nil)
        for wrong in [twice, short, outside, noEDID, placed] {
            #expect(throws: HypervisorError.self) { try harness.device.restore(.acceleratedGPU(wrong)) }
        }
        let linux = try AcceleratedGPUHarness()
        defer { linux.device.stop() }
        var paged = state
        paged.framebufferPages = [.init(offset: 0, bytes: Data(count: 4096))]
        #expect(throws: HypervisorError.self, "no BAR 0 memory") { try linux.device.restore(.acceleratedGPU(paged)) }
    }

    // A Linux desktop picks its scale from the EDID's size (ADR-0157), and Windows its default scale (ADR-0206).
    @Test func describesALinuxDisplaysSize() throws {
        let retina = DisplaySpec(width: 2880, height: 1800, scale: 2)
        let linux = try #require(AcceleratedVirtioGPU.edid(of: retina, system: .linux))
        let size = retina.linuxPhysicalSize
        #expect(linux.imageSize == EDID.ImageSize(width: size.width, height: size.height))
        let points = try #require(AcceleratedVirtioGPU.edid(of: DisplaySpec(width: 1440, height: 900), system: .linux))
        #expect(points.highRefreshRate == EDID.offeredHighRefreshRate, "120 Hz, as the engine's 2D GPU offers")
        let windows = retina.windowsPhysicalSize
        #expect(
            try #require(AcceleratedVirtioGPU.edid(of: retina, system: .windows)).imageSize
                == EDID.ImageSize(width: windows.width, height: windows.height))
        #expect(try #require(AcceleratedVirtioGPU.edid(of: retina, system: nil)).imageSize == nil)
        #expect(AcceleratedVirtioGPU.edid(of: DisplaySpec(width: 641, height: 480), system: .linux) == nil)
    }
}

extension VirtioGPU.ChangeState {
    var isFailed: Bool {
        if case .failed = self { true } else { false }
    }
}
