import Foundation
import OSMatesDomain
import OSMatesGPU
import OSMatesTesting
import Synchronization
import Testing
import Virtualization

@testable import OSMatesVirtualization

// What the transport copies, maps, writes back and drops, and a new display size told through a display event. The
// custom virtio device is macOS 27's (ADR-0221).
@Suite(.timeLimit(.minutes(1))) struct AcceleratedGPUTests {
    // A queue element; the transport's queue uses it, and the test reads it once given back.
    final class Element: GPUQueueElement, @unchecked Sendable {
        let request: Data
        let readable: Int
        let room: Int
        var written = Data()
        var givenBack = 0
        let returned = DispatchSemaphore(value: 0)

        init(_ request: [UInt8], readable: Int? = nil, room: Int = 1056) {
            self.request = Data(request)
            self.readable = readable ?? request.count
            self.room = room
        }

        var readableCount: Int { readable }
        var writableCount: Int { room - written.count }

        func read(count: Int) throws -> Data { request.prefix(count) }

        func write(_ data: Data) throws {
            written.append(data)
        }

        func giveBack() {
            givenBack += 1
            returned.signal()
        }

        func waitForReply() -> Bool {
            returned.wait(timeout: .now() + 10) == .success
        }
    }

    let renderer = FakeGPURenderer()
    let transport: GPUTransport

    init() throws {
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil)
        let renderer = renderer
        try gpu.start { renderer }
        transport = GPUTransport(gpu: gpu, queue: DispatchQueue(label: "test.gpu"))
    }

    func receive(
        _ element: Element, from index: Int = 0,
        map: @escaping (UInt64, Int) -> GPUMemoryRegion? = { _, _ in nil }
    ) {
        transport.queue.sync { transport.receive(element, from: index, map: map) }
    }

    @available(macOS 27.0, *)
    @Test func isAVirtioGPUWithVirglEDIDBlobsAndContextInit() throws {
        transport.gpu.stop()
        let gpu = try AcceleratedGPU(display: DisplaySpec(width: 2880, height: 1800, scale: 2)) { FakeGPURenderer() }
        defer { gpu.stop() }
        let configuration = gpu.configuration()
        #expect(configuration.deviceID == 16 && configuration.pciClassID == 0x03 && configuration.pciSubclassID == 0x80)
        #expect(configuration.virtioQueueCount == 2)
        // VIRGL, EDID, RESOURCE_BLOB, CONTEXT_INIT and BLOB_ALIGNMENT of the GPU's feature bits 0 to 23, beside what
        // the framework sets of the transport's; no RESOURCE_UUID.
        #expect(configuration.optionalFeatures.subset0 & 0xFF_FFFF == 0b11_1011)
        #expect(configuration.mandatoryFeatures.subset0 & 0xFF_FFFF == 0)
        // Two capsets, and blobs on the Mac's 16 KiB pages.
        #expect(
            configuration.deviceSpecificConfiguration?.configurationData
                == Data(VirtioGPURequests.words(0, 0, 1, 2, 16384)))
        #expect(!configuration.supportsSaveRestore, "the renderer's state is not saved")
        #expect(configuration.provider is VZCustomVirtioDeviceDelegateProvider)
        if VZCustomVirtioDeviceConfiguration.maximumAllowedSharedMemoryRegionCount > 0 {
            let region = try #require(configuration.sharedMemoryRegions.first)
            #expect(configuration.sharedMemoryRegions.count == 1)
            #expect(region.regionID == 1 && region.size == 4 << 30, "host-visible, 4 GiB of the guest's addresses")
        } else {
            #expect(configuration.sharedMemoryRegions.isEmpty)
        }
    }

    // Venus maps into the host-visible region, so a machine whose framework allows the device none gets two sets.
    @available(macOS 27.0, *)
    @Test func offersVenusWithTheHostVisibleRegion() throws {
        transport.gpu.stop()
        let gpu = try AcceleratedGPU(display: DisplaySpec(width: 1280, height: 800, scale: 1)) {
            let renderer = FakeGPURenderer()
            renderer.update { $0.capsets[4] = (0, 160) }
            return renderer
        }
        defer { gpu.stop() }
        let region = VZCustomVirtioDeviceConfiguration.maximumAllowedSharedMemoryRegionCount > 0
        #expect(gpu.gpu.capsets == (region ? [1, 2, 4] : [1, 2]))
        let space = gpu.configuration().deviceSpecificConfiguration?.configurationData
        #expect(space == Data(VirtioGPURequests.words(0, 0, 1, region ? 3 : 2, 16384)))
    }

    // ADR-0193 point 7: Apple Virtualization's region keeps the Mac's 16 KiB pages, which no record of a machine's driver
    // changes, so a driver without blob alignment still gets no Venus context there.
    @available(macOS 27.0, *)
    @Test func givesVenusOnlyToADriverWithBlobAlignment() throws {
        transport.gpu.stop()
        let gpu = try AcceleratedGPU(display: DisplaySpec(width: 1280, height: 800, scale: 1)) {
            let renderer = FakeGPURenderer()
            renderer.update { $0.capsets[4] = (0, 160) }
            return renderer
        }
        defer { gpu.stop() }
        guard gpu.gpu.capsets.contains(GPUProtocol.Capset.venus) else { return }
        gpu.gpu.attach(sharedMemory: FakeGPUSharedMemory(size: GPULimits.hostVisibleSize, page: 16384))
        func createVenusContext(_ id: UInt32) -> UInt32? {
            let name = Array("test".utf8) + [UInt8](repeating: 0, count: 60)
            let element = Element(
                VirtioGPURequests.header(0x0200, context: id) + VirtioGPURequests.words(4, GPUProtocol.Capset.venus)
                    + name)
            gpu.transport.queue.sync { gpu.transport.receive(element, from: 0) { _, _ in nil } }
            return element.waitForReply() ? VirtioGPURequests.type(of: element.written) : nil
        }

        gpu.driverStarted(features: [.virgl, .edid, .resourceBlob, .contextInit])
        #expect(createVenusContext(1) == 0x1205)
        gpu.driverStarted(features: .offered)
        #expect(createVenusContext(2) == 0x1100)
    }

    @Test func answersWithinTheRoomTheDriverGave() {
        defer { transport.gpu.stop() }
        let element = Element(VirtioGPURequests.header(0x0100), room: 24)
        receive(element)
        #expect(element.waitForReply())
        #expect(
            element.givenBack == 1 && element.written.count == 24
                && VirtioGPURequests.type(of: element.written) == 0x1101)
        let cursor = Element(
            VirtioGPURequests.header(0x0301) + VirtioGPURequests.words(0, 1, 1, 0, 0, 0, 0, 0), room: 0)
        receive(cursor, from: 1)
        #expect(cursor.waitForReply())
        #expect(cursor.givenBack == 1 && cursor.written.isEmpty, "Linux gives cursor requests no room")
    }

    // Shorter than a header, longer than any request, or from a queue the device has not: refused without a fence.
    @Test func refusesWhatItDoesNotRead() {
        defer { transport.gpu.stop() }
        renderer.update { $0.signalsOnPoll = true }
        for (element, index) in [
            (Element(Array(VirtioGPURequests.header(0x0100, fence: 3).prefix(23))), 0),
            (Element(VirtioGPURequests.header(0x0100, fence: 3), readable: transport.gpu.requestLimit + 1), 0),
            (Element(VirtioGPURequests.header(0x0100, fence: 3)), 2),
        ] {
            receive(element, from: index)
            #expect(element.waitForReply())
            #expect(element.written == Data(VirtioGPURequests.words(0x1200, 0, 0, 0, 0, 0)))
        }
        let unknown = Element(VirtioGPURequests.header(0x010B, fence: 5))
        receive(unknown)
        #expect(unknown.waitForReply())
        #expect(VirtioGPURequests.type(of: unknown.written) == 0x1200 && unknown.written[4] == 1, "its fence, in order")
    }

    // A guest blob's entries are guest memory the transport maps, as a backing's.
    @Test func mapsABlobsGuestMemory() throws {
        defer { transport.gpu.stop() }
        let memory = UnsafeMutableRawPointer.allocate(byteCount: 32768, alignment: 16384)
        defer { memory.deallocate() }
        let owner = NSObject()
        let ram: (UInt64, Int) -> GPUMemoryRegion? = { address, length in
            address >= 0x4000 && address + UInt64(length) <= 0xC000
                ? GPUMemoryRegion(bytes: memory + Int(address - 0x4000), length: length, owner: owner) : nil
        }
        transport.gpu.driverReady(features: .offered)
        func blob(_ id: UInt32, _ entries: [(UInt64, UInt32)]) -> Element {
            Element(
                VirtioGPURequests.header(0x010C) + VirtioGPURequests.words(id, 1, 0, UInt32(entries.count))
                    + withUnsafeBytes(of: UInt64(0).littleEndian, Array.init)
                    + withUnsafeBytes(of: UInt64(16384).littleEndian, Array.init)
                    + entries.flatMap {
                        withUnsafeBytes(of: $0.0.littleEndian, Array.init) + VirtioGPURequests.words($0.1, 0)
                    })
        }
        let outside = blob(1, [(0x4000, 8192), (0xA000, 16384)])
        receive(outside, map: ram)
        #expect(outside.waitForReply() && VirtioGPURequests.type(of: outside.written) == 0x1205)
        let inside = blob(1, [(0x4000, 8192), (0x8000, 8192)])
        receive(inside, map: ram)
        #expect(inside.waitForReply() && VirtioGPURequests.type(of: inside.written) == 0x1100)
        #expect(renderer.current.backings[1] == [8192, 8192])
    }

    @Test func mapsABackingInGuestMemory() throws {
        defer { transport.gpu.stop() }
        let memory = UnsafeMutableRawPointer.allocate(byteCount: 8192, alignment: 4096)
        defer { memory.deallocate() }
        let owner = NSObject()
        let ram: (UInt64, Int) -> GPUMemoryRegion? = { address, length in
            address >= 0x1000 && address + UInt64(length) <= 0x3000
                ? GPUMemoryRegion(bytes: memory + Int(address - 0x1000), length: length, owner: owner) : nil
        }
        let create = Element(VirtioGPURequests.header(0x0101) + VirtioGPURequests.words(1, 2, 32, 32))
        receive(create)
        #expect(create.waitForReply() && VirtioGPURequests.type(of: create.written) == 0x1100)
        func attach(_ entries: [(UInt64, UInt32)]) -> Element {
            Element(
                VirtioGPURequests.header(0x0106) + VirtioGPURequests.words(1, UInt32(entries.count))
                    + entries.flatMap {
                        withUnsafeBytes(of: $0.0.littleEndian, Array.init) + VirtioGPURequests.words($0.1, 0)
                    })
        }
        let outside = attach([(0x1000, 4096), (0x2800, 4096)])
        receive(outside, map: ram)
        #expect(outside.waitForReply() && VirtioGPURequests.type(of: outside.written) == 0x1205)
        let inside = attach([(0x1000, 4096), (0x9999, 0), (0x2000, 4096)])
        receive(inside, map: ram)
        #expect(inside.waitForReply() && VirtioGPURequests.type(of: inside.written) == 0x1100)
        #expect(renderer.current.backings[1] == [4096, 4096])
    }

    // A reply the GPU sent before a reset reaches the queue after it: the element is not the guest's any more.
    @available(macOS 27.0, *)
    @Test func dropsAReplyThatComesAfterAReset() {
        defer { transport.gpu.stop() }
        let element = Element(VirtioGPURequests.header(0x0100))
        transport.queue.sync {
            transport.receive(element, from: 0) { _, _ in nil }
            // The GPU's thread has answered once this returns; its reply waits behind this block.
            _ = transport.gpu.counters
            transport.reset()
        }
        transport.queue.sync {}
        #expect(element.givenBack == 0 && element.written.isEmpty)
        #expect(renderer.current.resets == 1)
        let next = Element(VirtioGPURequests.header(0x0100))
        receive(next)
        #expect(next.waitForReply() && next.givenBack == 1)
    }

    // MARK: - Display

    // What the guest would see of the configuration space, and the resizes its driver read.
    final class Seen: Sendable {
        let configurations = Mutex<[Data]>([])
        let reads = Mutex(0)
        private let wrote = DispatchSemaphore(value: 0)
        private let read = DispatchSemaphore(value: 0)

        func write(_ data: Data) {
            configurations.withLock { $0.append(data) }
            wrote.signal()
        }

        func wasRead() {
            reads.withLock { $0 += 1 }
            read.signal()
        }

        // Until `count` configurations were written in all.
        func waitForWrites(_ count: Int) -> Bool {
            while configurations.withLock({ $0.count }) < count {
                guard wrote.wait(timeout: .now() + 10) == .success else { return false }
            }
            return true
        }

        func waitForRead() -> Bool {
            read.wait(timeout: .now() + 10) == .success
        }
    }

    @available(macOS 27.0, *)
    func display(_ seen: Seen, driver: Bool, scanouts: Int = 1, connected: Int = 1) throws -> AcceleratedGPU {
        transport.gpu.stop()
        let gpu = try AcceleratedGPU(
            display: DisplaySpec(width: 1280, height: 800), scanouts: scanouts, connected: connected
        ) { FakeGPURenderer() }
        gpu.transport.queue.sync {
            gpu.writesConfiguration = { seen.write($0) }
            if driver {
                gpu.driverStarted(features: .offered)
            }
        }
        return gpu
    }

    @available(macOS 27.0, *)
    func ask(_ gpu: AcceleratedGPU, _ request: [UInt8]) -> Data {
        let element = Element(request)
        gpu.transport.queue.sync { gpu.transport.receive(element, from: 0) { _, _ in nil } }
        #expect(element.waitForReply())
        return element.written
    }

    // Linux reads events_read, the EDID and the display info, whose read clears the event and lets the resize go on.
    @available(macOS 27.0, *)
    @Test func announcesANewDisplayUntilTheDriverReadsIt() throws {
        let seen = Seen()
        let gpu = try display(seen, driver: true)
        defer { gpu.stop() }
        #expect(gpu.resize(display: 0, to: DisplaySpec(width: 1920, height: 1200)) { seen.wasRead() })
        #expect(seen.waitForWrites(1))
        #expect(
            seen.configurations.withLock { $0 } == [
                AcceleratedGPU.configurationSpace(events: 1, scanouts: 1, capsets: 2)
            ])
        #expect(seen.configurations.withLock { $0.first?.prefix(4) } == Data(VirtioGPURequests.words(1)), "events_read")
        let edid = ask(gpu, VirtioGPURequests.header(0x010A) + VirtioGPURequests.words(0, 0))
        #expect(VirtioGPURequests.type(of: edid) == 0x1104)
        #expect(Array(edid[32..<160]) == AcceleratedGPU.edid(of: DisplaySpec(width: 1920, height: 1200))?.bytes)
        #expect(seen.reads.withLock { $0 } == 0, "the EDID alone is not the read")
        let info = ask(gpu, VirtioGPURequests.header(0x0100))
        #expect(Array(info[24..<48]) == VirtioGPURequests.words(0, 0, 1920, 1200, 1, 0))
        #expect(seen.waitForRead())
        #expect(
            seen.configurations.withLock { $0 }
                == [
                    AcceleratedGPU.configurationSpace(events: 1, scanouts: 1, capsets: 2),
                    AcceleratedGPU.configurationSpace(scanouts: 1, capsets: 2),
                ])
        _ = ask(gpu, VirtioGPURequests.header(0x0100))
        gpu.transport.queue.sync {}
        #expect(seen.reads.withLock { $0 } == 1 && seen.configurations.withLock { $0.count } == 2)
    }

    // The window's pixels and the display's size at its scale, so a desktop that scales by density picks it; the EDID
    // of the same points at scale 1 says the same size (ADR-0157).
    @available(macOS 27.0, *)
    @Test func tellsTheDisplaysSizeAtItsScale() throws {
        let seen = Seen()
        let gpu = try display(seen, driver: false)
        defer { gpu.stop() }
        let retina = DisplaySpec(width: 2880, height: 1800, scale: 2)
        #expect(gpu.resize(display: 0, to: retina) { seen.wasRead() })
        #expect(seen.waitForRead())
        #expect(
            Array(ask(gpu, VirtioGPURequests.header(0x0100))[24..<48])
                == VirtioGPURequests.words(0, 0, 2880, 1800, 1, 0))
        let edid = [UInt8](ask(gpu, VirtioGPURequests.header(0x010A) + VirtioGPURequests.words(0, 0))[32..<160])
        #expect(edid == AcceleratedGPU.edid(of: retina)?.bytes)
        #expect(edid[21] == 29 && edid[22] == 18 && Array(edid[66..<69]) == [0x20, 0xB4, 0x10], "288 x 180 mm")
        let points = try #require(AcceleratedGPU.edid(of: DisplaySpec(width: 1440, height: 900))?.bytes)
        #expect(points[21] == 29 && points[22] == 18)
    }

    // Before a driver runs there is nobody to tell: the driver reads the new size when it starts.
    @available(macOS 27.0, *)
    @Test func answersAtOnceWithoutADriver() throws {
        let seen = Seen()
        let gpu = try display(seen, driver: false)
        defer { gpu.stop() }
        #expect(gpu.resize(display: 0, to: DisplaySpec(width: 2560, height: 1600)) { seen.wasRead() })
        #expect(seen.waitForRead())
        #expect(seen.configurations.withLock { $0 }.isEmpty)
        #expect(
            Array(ask(gpu, VirtioGPURequests.header(0x0100))[24..<48])
                == VirtioGPURequests.words(0, 0, 2560, 1600, 1, 0))
    }

    @available(macOS 27.0, *)
    @Test func refusesASizeNoEDIDDescribes() throws {
        let seen = Seen()
        let gpu = try display(seen, driver: true)
        defer { gpu.stop() }
        for display in [
            DisplaySpec(width: 4096, height: 2160), DisplaySpec(width: 2880, height: 4096),
            DisplaySpec(width: 100, height: 100), DisplaySpec(width: 1921, height: 1200),
            DisplaySpec(width: 2880, height: 1801, scale: 2),
        ] {
            #expect(!gpu.resize(display: 0, to: display) { seen.wasRead() }, "\(display)")
        }
        #expect(
            Array(ask(gpu, VirtioGPURequests.header(0x0100))[24..<48]) == VirtioGPURequests.words(0, 0, 1280, 800, 1, 0)
        )
        #expect(seen.reads.withLock { $0 } == 0 && seen.configurations.withLock { $0 }.isEmpty)
    }

    // A reset, a stop or a machine that stops ends the wait: no driver reads the display any more.
    @available(macOS 27.0, *)
    @Test func aDriverThatEndsAnswersWhoWaits() throws {
        let seen = Seen()
        let gpu = try display(seen, driver: true)
        #expect(gpu.resize(display: 0, to: DisplaySpec(width: 1920, height: 1200)) { seen.wasRead() })
        #expect(seen.waitForWrites(1))
        gpu.transport.queue.sync { gpu.driverEnded() }
        #expect(seen.waitForRead())
        #expect(seen.configurations.withLock { $0.last } == AcceleratedGPU.configurationSpace(scanouts: 1, capsets: 2))
        gpu.transport.queue.sync { gpu.driverStarted(features: .offered) }
        #expect(gpu.resize(display: 0, to: DisplaySpec(width: 1600, height: 1000)) { seen.wasRead() })
        #expect(seen.waitForWrites(3))
        gpu.stop()
        #expect(seen.waitForRead())
        #expect(gpu.resize(display: 0, to: DisplaySpec(width: 1280, height: 800)) { seen.wasRead() })
        #expect(seen.waitForRead(), "a stopped GPU has no driver to wait for")
        #expect(seen.reads.withLock { $0 } == 3 && seen.configurations.withLock { $0.count } == 3)
    }
    // MARK: - Ports (ADR-0226)

    // GET_DISPLAY_INFO's scanout: x, y, width, height, enabled and flags.
    static func mode(_ info: Data, _ scanout: Int) -> [UInt8] {
        Array(info[(24 + 24 * scanout)..<(48 + 24 * scanout)])
    }

    // A Linux machine's GPU has 4 ports for the run, in a configuration space whose size never changes; each port's
    // EDID names it by its serial number, which the guest agent matches outputs by.
    @available(macOS 27.0, *)
    @Test func aGPUOfPortsHasFourScanoutsEachWithItsSerial() throws {
        let seen = Seen()
        let gpu = try display(seen, driver: false, scanouts: 4, connected: 2)
        defer { gpu.stop() }
        #expect(
            gpu.configuration().deviceSpecificConfiguration?.configurationData
                == Data(VirtioGPURequests.words(0, 0, 4, 2, 16384)))
        #expect(
            AcceleratedGPU.configurationSpace(events: 1, scanouts: 4, capsets: 2).count
                == AcceleratedGPU.configurationSpace(scanouts: 1, capsets: 2).count)
        let info = ask(gpu, VirtioGPURequests.header(0x0100))
        #expect(Self.mode(info, 0) == VirtioGPURequests.words(0, 0, 1280, 800, 1, 0))
        #expect(Self.mode(info, 1) == VirtioGPURequests.words(1280, 0, 1280, 800, 1, 0), "side by side")
        #expect(
            Self.mode(info, 2) == VirtioGPURequests.words(0, 0, 1280, 800, 0, 0)
                && Self.mode(info, 3)[16..<20] == [0, 0, 0, 0])
        for port in 0..<4 {
            let edid = [UInt8](
                ask(gpu, VirtioGPURequests.header(0x010A) + VirtioGPURequests.words(UInt32(port), 0))[32..<160])
            #expect(Array(edid[12..<16]) == VirtioGPURequests.words(UInt32(port + 1)), "serial number of port \(port)")
        }
        #expect(!gpu.resize(display: 4, to: DisplaySpec(width: 1920, height: 1200)) { seen.wasRead() })
    }

    // Connecting and disconnecting monitors is one display event until the driver reads the display info, through the
    // configuration update a resize uses; port 0 stays connected.
    @available(macOS 27.0, *)
    @Test func connectingPortsIsOneDisplayEvent() throws {
        let seen = Seen()
        let gpu = try display(seen, driver: true, scanouts: 4, connected: 1)
        defer { gpu.stop() }
        gpu.setConnections([1, 2, 3]) { seen.wasRead() }
        #expect(seen.waitForWrites(1))
        gpu.transport.queue.sync {}
        #expect(
            seen.configurations.withLock { $0 } == [
                AcceleratedGPU.configurationSpace(events: 1, scanouts: 4, capsets: 2)
            ])
        let info = ask(gpu, VirtioGPURequests.header(0x0100))
        #expect((0..<4).allSatisfy { Self.mode(info, $0)[16] == 1 }, "every port connected")
        #expect(seen.waitForRead())
        #expect(seen.configurations.withLock { $0.last } == AcceleratedGPU.configurationSpace(scanouts: 4, capsets: 2))

        gpu.setConnections([0, 1]) { seen.wasRead() }
        #expect(seen.waitForWrites(3))
        let fewer = ask(gpu, VirtioGPURequests.header(0x0100))
        #expect(
            [0, 1].allSatisfy { Self.mode(fewer, $0)[16] == 1 } && [2, 3].allSatisfy { Self.mode(fewer, $0)[16] == 0 })
        #expect(seen.waitForRead())
        gpu.setConnections([1]) { seen.wasRead() }
        #expect(seen.waitForRead(), "nothing changed, nothing to announce")
        #expect(seen.configurations.withLock { $0.count } == 4 && seen.reads.withLock { $0 } == 3)
    }

    // A later port takes its own size, which its EDID describes.
    @available(macOS 27.0, *)
    @Test func aLaterPortTakesItsOwnSize() throws {
        let seen = Seen()
        let gpu = try display(seen, driver: false, scanouts: 4, connected: 2)
        defer { gpu.stop() }
        let retina = DisplaySpec(width: 2880, height: 1800, scale: 2)
        #expect(gpu.resize(display: 1, to: retina) { seen.wasRead() })
        #expect(seen.waitForRead())
        let info = ask(gpu, VirtioGPURequests.header(0x0100))
        #expect(Self.mode(info, 0) == VirtioGPURequests.words(0, 0, 1280, 800, 1, 0))
        #expect(Self.mode(info, 1) == VirtioGPURequests.words(1280, 0, 2880, 1800, 1, 0))
        let edid = [UInt8](ask(gpu, VirtioGPURequests.header(0x010A) + VirtioGPURequests.words(1, 0))[32..<160])
        #expect(edid == AcceleratedGPU.edid(of: retina, serial: 2)?.bytes)
    }
}
