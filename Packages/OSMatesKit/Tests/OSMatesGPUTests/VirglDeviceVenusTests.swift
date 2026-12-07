import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesGPU

// Venus: offered with the region, for a driver that keeps to the region's pages, bounded, and the server's word checked.
@Suite struct VirglDeviceVenusTests {
    typealias R = GPURequests

    let renderer = FakeGPURenderer()
    let region = FakeGPUSharedMemory(size: 1 << 20)
    let ram = TestRAM()
    let replies = VirglDeviceTests.Collected()

    init() {
        renderer.region = region
        renderer.update { $0.capsets[4] = (0, 160) }
    }

    func makeDevice(limits: GPULimits = .standard, hostVisible: Bool = true) -> VirglDevice {
        let device = VirglDevice(
            renderer: renderer, width: 1280, height: 800, edid: nil, limits: limits, hostVisible: hostVisible)
        device.features = .offered
        if hostVisible {
            device.sharedMemory = region
        }
        return device
    }

    @discardableResult
    func send(_ device: VirglDevice, _ request: GPURequest) -> Data? {
        let before = replies.withLock { $0.count }
        device.execute(request, on: .control, backing: ram.regions(of: request)) { reply in
            replies.withLock { $0.append(reply) }
        }
        return replies.withLock { $0.count > before ? $0.last : nil }
    }

    func type(_ device: VirglDevice, _ request: GPURequest) -> UInt32? {
        send(device, request).map(R.type)
    }

    @Test func offersVenusOnlyWithTheHostVisibleRegion() throws {
        #expect(makeDevice().capsets == [1, 2, 4])
        let device = makeDevice(hostVisible: false)
        #expect(device.capsets == [1, 2])
        let info = try #require(send(device, R.request(R.header(0x0108) + R.words(2, 0))))
        #expect(R.type(of: info) == 0x1205, "two capability sets")
        #expect(type(device, R.contextCreate(1, contextInit: 4)) == 0x1205)
        #expect(renderer.current.contexts.isEmpty)
    }

    // Linux before 7.2 places blobs on its own 4 KiB pages, which no map into a region of the Mac's 16 KiB pages takes,
    // as Virtualization.framework's has and the engine's until the machine records the driver.
    @Test func makesAVenusContextForADriverThatKeepsToTheMacsPages() {
        let device = makeDevice()
        device.features = [.virgl, .edid, .resourceBlob, .contextInit]
        #expect(type(device, R.contextCreate(1, contextInit: 4)) == 0x1205)
        #expect(type(device, R.contextCreate(1, contextInit: 2)) == 0x1100, "OpenGL goes on")
        device.features = .offered
        #expect(type(device, R.contextCreate(2, contextInit: 4)) == 0x1100)
        #expect(renderer.current.contextCapsets == [1: 2, 2: 4])
        #expect(device.counters.contexts == 2 && device.counters.serverContexts == 1)
    }

    // A driver that takes no BLOB_ALIGNMENT, Linux's before 7.2 or a Windows 3D driver, places Venus memory on its own
    // 4 KiB pages, which a region of 4 KiB pages on the engine maps where the driver put it; without the region there is
    // still no Venus.
    @Test func makesAVenusContextForAnyBlobDriverOnARegionOf4KiBPages() {
        let small = FakeGPUSharedMemory(size: 1 << 20, page: 4096)
        renderer.region = small
        let device = makeDevice()
        device.sharedMemory = small
        device.features = [.virgl, .edid, .resourceBlob, .contextInit]
        #expect(type(device, R.contextCreate(1, contextInit: 4)) == 0x1100)
        #expect(type(device, R.createBlob(2, size: 12288)) == 0x1100)
        #expect(send(device, R.mapBlob(2, at: 4096)) == nil)
        small.answer()
        #expect(replies.withLock { $0.last.map(R.type) } == 0x1106)
        #expect(small.current.mapped[4096]?.length == 12288 && small.current.violations.isEmpty)
        device.features = [.virgl, .edid, .contextInit]
        #expect(type(device, R.contextCreate(3, contextInit: 4)) == 0x1205, "no blobs")
        device.features = [.virgl, .edid, .resourceBlob, .contextInit]
        let regionless = makeDevice(hostVisible: false)
        regionless.features = device.features
        #expect(type(regionless, R.contextCreate(4, contextInit: 4)) == 0x1205)
        #expect(device.counters.serverContexts == 1 && renderer.current.violations.isEmpty)
    }

    @Test func boundsServerContexts() {
        let device = makeDevice(
            limits: GPULimits(
                resources: 8, resourceBytes: 1 << 20, contexts: 4, backingEntries: 8, requestBytes: 4096,
                serverContexts: 2))
        #expect(type(device, R.contextCreate(1, contextInit: 4)) == 0x1100)
        #expect(type(device, R.contextCreate(2, contextInit: 4)) == 0x1100)
        #expect(type(device, R.contextCreate(3, contextInit: 4)) == 0x1201, "past the render server's contexts")
        #expect(type(device, R.contextCreate(3, contextInit: 2)) == 0x1100, "an OpenGL context still fits")
        #expect(type(device, R.request(R.header(0x0201, context: 1))) == 0x1100)
        #expect(device.counters.serverContexts == 1)
        #expect(type(device, R.contextCreate(4, contextInit: 4)) == 0x1100, "the destroyed one's room")
        #expect(type(device, R.contextCreate(5, contextInit: 2)) == 0x1100)
        #expect(type(device, R.contextCreate(6, contextInit: 2)) == 0x1201, "past the contexts")
        device.reset()
        #expect(device.counters.serverContexts == 0 && device.counters.contexts == 0)
        #expect(renderer.current.violations.isEmpty)
    }

    // A Windows 3D driver makes a VIRGL context beside each process's Venus or Direct3D context, and one for each GDI
    // device: its limits hold 64 processes with both and as many contexts again. Only the contexts differ from Linux's.
    @Test func windowsLimitsHoldAVirglContextBesideEachServerOne() {
        var others = GPULimits.windows
        others.contexts = GPULimits.standard.contexts
        others.serverContexts = GPULimits.standard.serverContexts
        #expect(GPULimits.windows.contexts == 256 && GPULimits.windows.serverContexts == 64 && others == .standard)
        let device = makeDevice(limits: .windows)
        for process in UInt32(0)..<64 {
            #expect(type(device, R.contextCreate(2 * process + 1, contextInit: 4)) == 0x1100)
            #expect(type(device, R.contextCreate(2 * process + 2, contextInit: 2)) == 0x1100)
        }
        #expect(type(device, R.contextCreate(129, contextInit: 4)) == 0x1201, "past the render server's contexts")
        for id in UInt32(129)...256 {
            #expect(type(device, R.contextCreate(id, contextInit: 2)) == 0x1100)
        }
        #expect(type(device, R.contextCreate(257, contextInit: 2)) == 0x1201, "past the contexts")
        #expect(device.counters.peakContexts == 256 && device.counters.peakServerContexts == 64)
    }

    // The most at once of each, which destroys and resets do not lower.
    @Test func keepsThePeaksAcrossDestroysAndResets() {
        let device = makeDevice()
        send(device, R.contextCreate(1, contextInit: 4))
        send(device, R.contextCreate(2, contextInit: 2))
        send(device, R.createBlob(3, size: 32768))
        #expect(send(device, R.mapBlob(3, at: 0)) == nil)
        region.answer()
        #expect(type(device, R.request(R.header(0x0201, context: 2))) == 0x1100)
        device.reset()
        region.answer()
        let counters = device.counters
        #expect(counters.contexts == 0 && counters.mappedBytes == 0 && counters.resourceBytes == 0)
        #expect(counters.peakContexts == 2 && counters.peakServerContexts == 1)
        #expect(counters.peakResourceBytes == 32768 && counters.peakMappedBytes == 32768)
    }

    // Linux takes cached, uncached and write-combined memory; the render server's word is not enough for more.
    @Test func refusesACacheModeLinuxDoesNotKnow() {
        let device = makeDevice()
        send(device, R.contextCreate(1, contextInit: 4))
        send(device, R.createBlob(2, size: 32768))
        for mode: UInt32 in [0, 4, 0x13] {
            renderer.update { $0.mapCache = mode }
            #expect(type(device, R.mapBlob(2, at: 0)) == 0x1200, "\(mode)")
        }
        #expect(region.current.operations.isEmpty && renderer.current.maps.isEmpty)
        renderer.update { $0.mapCache = 3 }
        #expect(send(device, R.mapBlob(2, at: 0)) == nil, "write-combined goes to the region")
        region.answer()
        #expect(replies.withLock { $0.last.map(R.type) } == 0x1106)
        #expect(device.counters.mappedBytes == 32768 && renderer.current.violations.isEmpty)
    }

    // The renderer maps a Venus blob only from the server's shared memory, so it learns which context made each.
    @Test func namesTheCapsetOfTheContextThatMadeTheBlob() {
        let device = makeDevice()
        send(device, R.contextCreate(1, contextInit: 4))
        send(device, R.contextCreate(2, contextInit: 2))
        send(device, R.createBlob(3, context: 1))
        send(device, R.createBlob(4, context: 2))
        #expect(type(device, R.request(R.header(0x0201, context: 1))) == 0x1100)
        send(device, R.contextCreate(1, contextInit: 2))
        for (blob, offset): (UInt32, UInt64) in [(3, 0), (4, 16384)] {
            #expect(send(device, R.mapBlob(blob, at: offset)) == nil)
            region.answer()
            #expect(replies.withLock { $0.last.map(R.type) } == 0x1106, "blob \(blob)")
        }
        #expect(renderer.current.maps.count == 2 && renderer.current.violations.isEmpty)
    }
}
