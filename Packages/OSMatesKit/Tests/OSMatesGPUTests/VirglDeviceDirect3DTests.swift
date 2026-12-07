import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesGPU

// Direct3D: a Windows device's with the region, made as Venus contexts are and counted with them.
@Suite struct VirglDeviceDirect3DTests {
    typealias R = GPURequests

    let renderer = FakeGPURenderer()
    let region = FakeGPUSharedMemory(size: 1 << 20, page: 4096)
    let ram = TestRAM()
    let replies = VirglDeviceTests.Collected()

    init() {
        renderer.region = region
        renderer.update {
            $0.capsets[4] = (0, 160)
            $0.capsets[7] = (0, 60)
        }
    }

    func makeDevice(limits: GPULimits = .windows, hostVisible: Bool = true, direct3D: Bool = true) -> VirglDevice {
        let device = VirglDevice(
            renderer: renderer, width: 1280, height: 800, edid: nil, limits: limits, hostVisible: hostVisible,
            direct3D: direct3D)
        device.features = [.virgl, .edid, .resourceBlob, .contextInit]
        if hostVisible {
            device.sharedMemory = region
        }
        return device
    }

    func type(_ device: VirglDevice, _ request: GPURequest) -> UInt32? {
        let before = replies.withLock { $0.count }
        device.execute(request, on: .control, backing: ram.regions(of: request)) { reply in
            replies.withLock { $0.append(reply) }
        }
        return replies.withLock { $0.count > before ? $0.last.map(R.type) : nil }
    }

    // Linux has no driver for it, and it maps its memory as Venus does.
    @Test func offersDirect3DOnlyToAWindowsDeviceWithTheRegion() {
        #expect(makeDevice().capsets == [1, 2, 4, 7])
        #expect(makeDevice(direct3D: false).capsets == [1, 2, 4])
        let regionless = makeDevice(hostVisible: false)
        #expect(regionless.capsets == [1, 2])
        #expect(type(regionless, R.contextCreate(1, contextInit: 7)) == 0x1205)
        let linux = makeDevice(direct3D: false)
        #expect(type(linux, R.contextCreate(1, contextInit: 7)) == 0x1205)
        #expect(renderer.current.contexts.isEmpty)
    }

    @Test func makesADirect3DContextForADriverWithBlobsAndContextInit() {
        let device = makeDevice()
        device.features = [.virgl, .edid, .contextInit]
        #expect(type(device, R.contextCreate(1, contextInit: 7)) == 0x1205, "no blobs")
        device.features = [.virgl, .edid, .resourceBlob, .contextInit]
        #expect(type(device, R.contextCreate(1, contextInit: 7)) == 0x1100)
        #expect(type(device, R.contextCreate(2, contextInit: 2)) == 0x1100, "the driver's VIRGL context beside it")
        #expect(type(device, R.createBlob(3, context: 1)) == 0x1100)
        #expect(renderer.current.contextCapsets == [1: 7, 2: 2])
        #expect(device.counters.contexts == 2 && device.counters.serverContexts == 1)
        #expect(type(device, R.request(R.header(0x0201, context: 1))) == 0x1100)
        #expect(device.counters.serverContexts == 0 && renderer.current.violations.isEmpty)
    }

    // On the Mac's 16 KiB pages a driver without BLOB_ALIGNMENT would place its memory where no map goes.
    @Test func refusesADirect3DContextOffTheRegionsPages() {
        let large = FakeGPUSharedMemory(size: 1 << 20)
        renderer.region = large
        let device = makeDevice()
        device.sharedMemory = large
        #expect(type(device, R.contextCreate(1, contextInit: 7)) == 0x1205)
        device.features = .offered
        #expect(type(device, R.contextCreate(1, contextInit: 7)) == 0x1100, "with BLOB_ALIGNMENT")
    }

    // Each is a process of the render server's, as a Venus context is, so both share one bound.
    @Test func countsDirect3DContextsWithTheVenusOnes() {
        let device = makeDevice(
            limits: GPULimits(
                resources: 8, resourceBytes: 1 << 20, contexts: 8, backingEntries: 8, requestBytes: 4096,
                serverContexts: 2))
        #expect(type(device, R.contextCreate(1, contextInit: 4)) == 0x1100)
        #expect(type(device, R.contextCreate(2, contextInit: 7)) == 0x1100)
        #expect(type(device, R.contextCreate(3, contextInit: 7)) == 0x1201, "past the render server's contexts")
        #expect(type(device, R.contextCreate(3, contextInit: 4)) == 0x1201)
        #expect(type(device, R.contextCreate(3, contextInit: 2)) == 0x1100)
        #expect(type(device, R.request(R.header(0x0201, context: 2))) == 0x1100)
        #expect(type(device, R.contextCreate(4, contextInit: 7)) == 0x1100, "the destroyed one's room")
        #expect(device.counters.serverContexts == 2 && device.counters.peakServerContexts == 2)
        device.reset()
        #expect(device.counters.serverContexts == 0 && renderer.current.violations.isEmpty)
    }

    // The Windows 3D driver's fences on a Direct3D context's rings, event rings among them, come back per ring.
    @Test func repliesToEachRingOfADirect3DContextOnItsOwnFence() {
        let device = makeDevice()
        #expect(type(device, R.contextCreate(1, contextInit: 7)) == 0x1100)
        #expect(type(device, R.submit(1, [], fence: 5, ring: 40)) == nil)
        #expect(type(device, R.submit(1, [], fence: 6, ring: 1)) == nil)
        renderer.signal(6, context: 1, ring: 1)
        #expect(replies.withLock { $0.last.flatMap(R.fence) } == 6, "ring 1 does not wait for ring 40")
        renderer.signal(5, context: 1, ring: 40)
        #expect(replies.withLock { $0.last.flatMap(R.fence) } == 5)
    }
}
