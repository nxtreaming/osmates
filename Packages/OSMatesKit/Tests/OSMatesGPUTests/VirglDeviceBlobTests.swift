import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesGPU

// Blob resources, the host-visible region, contexts by capability set and fences per ring, as Venus needs them.
@Suite struct VirglDeviceBlobTests {
    typealias R = GPURequests

    let renderer = FakeGPURenderer()
    let region = FakeGPUSharedMemory(size: 1 << 20)
    let ram = TestRAM()
    let replies = VirglDeviceTests.Collected()

    init() {
        renderer.region = region
    }

    func makeDevice(limits: GPULimits = .standard, features: GPUFeatures = .offered) -> VirglDevice {
        let device = VirglDevice(
            renderer: renderer, width: 1280, height: 800, edid: nil, limits: limits, hostVisible: true)
        device.features = features
        device.sharedMemory = region
        return device
    }

    // The reply when it comes at once; nil while it waits.
    @discardableResult
    func send(_ device: VirglDevice, _ request: GPURequest, on queue: GPUQueue = .control) -> Data? {
        let before = replies.withLock { $0.count }
        device.execute(request, on: queue, backing: ram.regions(of: request)) { reply in
            replies.withLock { $0.append(reply) }
        }
        return replies.withLock { $0.count > before ? $0.last : nil }
    }

    func type(_ device: VirglDevice, _ request: GPURequest, on queue: GPUQueue = .control) -> UInt32? {
        send(device, request, on: queue).map(R.type)
    }

    var delivered: [Data] { replies.withLock { $0 } }

    func clearReplies() {
        replies.withLock { $0.removeAll() }
    }

    // A context of VIRGL2, as Mesa's virgl driver makes one with CONTEXT_INIT, and a mapped host blob in it.
    func mapped(_ device: VirglDevice, blob: UInt32 = 2, at offset: UInt64 = 0, size: UInt64 = 32768) {
        if renderer.current.contexts[1] == nil {
            send(device, R.contextCreate(1, contextInit: 2))
        }
        send(device, R.createBlob(blob, size: size))
        send(device, R.mapBlob(blob, at: offset))
        region.answer()
    }

    var noViolations: Bool {
        renderer.current.violations.isEmpty && region.current.violations.isEmpty
    }

    // MARK: - Blobs

    @Test func makesBlobsOfGuestAndHostMemory() {
        let device = makeDevice()
        #expect(type(device, R.contextCreate(1, contextInit: 2)) == 0x1100)
        let guest = R.createBlob(1, memory: 1, flags: 0, blob: 0, size: 16384, entries: [(TestRAM.base, 16384)])
        #expect(type(device, guest) == 0x1100)
        #expect(renderer.current.blobs[1]?.blob.memory == 1 && renderer.current.backings[1] == [16384])
        #expect(type(device, R.createBlob(2, blob: 7, size: 32768)) == 0x1100)
        #expect(renderer.current.blobs[2]?.blob.id == 7 && renderer.current.blobs[2]?.context == 1)
        let both = R.createBlob(3, memory: 3, size: 16384, entries: [(TestRAM.base, 8192), (TestRAM.base, 8192)])
        #expect(type(device, both) == 0x1100)
        let counters = device.counters
        #expect(counters.resources == 3 && counters.backingEntries == 3)
        #expect(counters.resourceBytes == 32768 + 16384, "the host's memory counts, the guest's does not")
        #expect(type(device, R.attach(2, [(TestRAM.base, 4096)])) == 0x1200, "a blob has its memory from the start")
        #expect(type(device, R.unref(1)) == 0x1100 && type(device, R.unref(3)) == 0x1100)
        #expect(renderer.current.backings.isEmpty && device.counters.backingEntries == 0)
        #expect(noViolations)
    }

    @Test func refusesBlobsItCannotHave() {
        let device = makeDevice(
            limits: GPULimits(
                resources: 8, resourceBytes: 1 << 16, contexts: 2, backingEntries: 2, requestBytes: 4096))
        send(device, R.contextCreate(1, contextInit: 2))
        send(device, R.createBlob(1))
        #expect(type(device, R.createBlob(0)) == 0x1203, "resource 0")
        #expect(type(device, R.createBlob(1)) == 0x1203, "the resource exists")
        #expect(type(device, R.createBlob(2, memory: 4)) == 0x1205, "guest VRAM is not offered")
        #expect(type(device, R.createBlob(2, size: 0)) == 0x1205)
        #expect(type(device, R.createBlob(2, flags: 8)) == 0x1205, "an unknown flag")
        #expect(type(device, R.createBlob(2, entries: [(TestRAM.base, 16384)])) == 0x1205, "host memory has no entries")
        #expect(type(device, R.createBlob(2, memory: 1, entries: [])) == 0x1205, "guest memory has entries")
        #expect(type(device, R.createBlob(2, memory: 1, size: 32768, entries: [(TestRAM.base, 16384)])) == 0x1205)
        #expect(type(device, R.createBlob(2, memory: 1, entries: [(0x9000_0000, 16384)])) == 0x1205, "outside RAM")
        let three = [(TestRAM.base, UInt32(8192)), (TestRAM.base, 4096), (TestRAM.base, 4096)]
        #expect(type(device, R.createBlob(2, memory: 1, entries: three)) == 0x1201, "two backing entries at most")
        #expect(type(device, R.createBlob(2, context: 9)) == 0x1204, "host memory is a context's")
        #expect(type(device, R.createBlob(2, size: 1 << 17)) == 0x1201, "past the resources' bytes")
        renderer.update { $0.failing = [.blob] }
        #expect(type(device, R.createBlob(2)) == 0x1200, "no host memory of that id")
        #expect(device.counters.resources == 1 && device.counters.rendererErrors == 1)
        renderer.update { $0.failing = [] }
        device.features = .unnegotiated
        #expect(type(device, R.createBlob(2)) == 0x1200, "the driver did not take RESOURCE_BLOB")
        #expect(type(device, R.mapBlob(1, at: 0)) == 0x1200)
        #expect(renderer.current.blobs.count == 1 && noViolations)
    }

    // MARK: - Alignment

    // On a region of the Mac's 16 KiB pages, as Virtualization.framework's or a Linux VM's on the engine, a driver that
    // took BLOB_ALIGNMENT sizes its blobs to them; one before Linux 7.2 places them on its own 4 KiB pages, which such a
    // region cannot map: those maps are refused and nothing reaches the region.
    @Test func refusesWhatIsOffTheMacsPages() {
        let device = makeDevice()
        send(device, R.contextCreate(1, contextInit: 2))
        #expect(type(device, R.createBlob(1, size: 4096)) == 0x1205, "BLOB_ALIGNMENT promised 16 KiB")
        device.features.remove(.blobAlignment)
        #expect(type(device, R.createBlob(1, size: 4096)) == 0x1100, "an older driver's blob")
        #expect(type(device, R.mapBlob(1, at: 0)) == 0x1205, "its size is off the pages")
        #expect(type(device, R.createBlob(2, size: 16384)) == 0x1100)
        #expect(type(device, R.mapBlob(2, at: 4096)) == 0x1205, "its offset is off the pages")
        #expect(type(device, R.mapBlob(2, at: 1 << 20)) == 0x1205, "past the region")
        #expect(region.current.operations.isEmpty && renderer.current.maps.isEmpty)
        renderer.update { $0.mapMisalignment = 4096 }
        #expect(type(device, R.mapBlob(2, at: 0)) == 0x1200, "the renderer's memory is off the pages")
        renderer.update {
            $0.mapMisalignment = 0
            $0.mapCache = 0
        }
        #expect(type(device, R.mapBlob(2, at: 0)) == 0x1200, "no cache mode, which Linux cannot map")
        #expect(region.current.operations.isEmpty && renderer.current.maps.isEmpty)
        #expect(device.counters.mappedBytes == 0 && noViolations)
    }

    // A region of 4 KiB pages, a Windows guest's on the engine or a Linux guest's whose driver needs them: blobs size
    // and map on them, with BLOB_ALIGNMENT or without, and the renderer's memory still starts on a page of the Mac's.
    @Test func mapsOnTheRegionsPagesWhenTheyAre4KiB() {
        let small = FakeGPUSharedMemory(size: 1 << 20, page: 4096)
        renderer.region = small
        let device = makeDevice()
        device.sharedMemory = small
        send(device, R.contextCreate(1, contextInit: 2))
        #expect(type(device, R.createBlob(1, size: 4096)) == 0x1100, "BLOB_ALIGNMENT promised the region's 4 KiB")
        #expect(type(device, R.createBlob(2, size: 2048)) == 0x1205)
        device.features.remove(.blobAlignment)
        #expect(type(device, R.createBlob(3, size: 12288)) == 0x1100)
        for (blob, offset): (UInt32, UInt64) in [(1, 4096), (3, 8192)] {
            #expect(send(device, R.mapBlob(blob, at: offset)) == nil)
            small.answer()
            #expect(replies.withLock { $0.last.map(R.type) } == 0x1106, "blob \(blob)")
        }
        #expect(type(device, R.createBlob(4, size: 4096)) == 0x1100)
        #expect(type(device, R.mapBlob(4, at: 2048)) == 0x1205, "off the region's pages")
        #expect(type(device, R.mapBlob(4, at: 16384)) == 0x1205, "over blob 3")
        renderer.update { $0.mapMisalignment = 4096 }
        #expect(type(device, R.mapBlob(4, at: 20480)) == 0x1200, "the renderer's memory is off the Mac's pages")
        #expect(small.current.mapped.mapValues { $0.length } == [4096: 4096, 8192: 12288])
        #expect(device.counters.mappedBytes == 16384 && small.current.violations.isEmpty && noViolations)
    }

    // MARK: - Mapping

    // The reply waits for the region; requests after it wait too, the cursor's do not.
    @Test func answersAMapOnceTheRegionMapped() throws {
        let device = makeDevice()
        send(device, R.contextCreate(1, contextInit: 2))
        send(device, R.createBlob(2, size: 32768))
        clearReplies()
        #expect(send(device, R.mapBlob(2, at: 16384)) == nil, "it waits for the region")
        #expect(region.current.operations == [.map(offset: 16384, length: 32768)])
        #expect(renderer.current.maps[2] == 32768)
        #expect(send(device, R.request(R.header(0x0100))) == nil, "held behind the map")
        #expect(type(device, R.request(R.header(0x0301) + R.words(0, 1, 1, 0, 0, 0, 0, 0)), on: .cursor) == 0x1100)
        region.answer()
        let answers = delivered
        #expect(answers.map(R.type) == [0x1100, 0x1106, 0x1101], "the cursor's, the map's, then the held one")
        #expect(answers[1].count == 32 && [UInt8](answers[1][24..<28]) == R.words(1), "cached, as the renderer said")
        #expect(device.counters.mappedBytes == 32768)
        #expect(type(device, R.mapBlob(2, at: 65536)) == 0x1200, "mapped already")
        send(device, R.createBlob(3, size: 16384))
        #expect(type(device, R.mapBlob(3, at: 32768)) == 0x1205, "over blob 2")
        #expect(type(device, R.mapBlob(3, at: 0)) == nil)
        region.answer()
        #expect(device.counters.mappedBytes == 49152)
        #expect(region.current.mapped.count == 2 && noViolations)
    }

    // The renderer lets go of the memory only once the region no longer shows it.
    @Test func unmapsBeforeTheRendererLetsGo() {
        let device = makeDevice()
        mapped(device)
        clearReplies()
        #expect(send(device, R.unmapBlob(2)) == nil)
        #expect(renderer.current.maps[2] != nil, "the guest still sees it")
        region.answer()
        #expect(delivered.map(R.type) == [0x1100])
        #expect(renderer.current.maps.isEmpty && region.current.mapped.isEmpty && device.counters.mappedBytes == 0)
        #expect(type(device, R.unmapBlob(2)) == 0x1200, "not mapped")
        #expect(type(device, R.unmapBlob(9)) == 0x1203)
        #expect(type(device, R.mapBlob(2, at: 0)) == nil, "it maps again")
        region.answer()
        #expect(noViolations)
    }

    // Linux unmaps before it unreferences, but a guest need not: the unref unmaps first.
    @Test func anUnrefOfAMappedBlobUnmapsFirst() {
        let device = makeDevice()
        mapped(device)
        clearReplies()
        #expect(send(device, R.unref(2)) == nil)
        #expect(renderer.current.blobs[2] != nil)
        region.answer()
        #expect(delivered.map(R.type) == [0x1100])
        #expect(renderer.current.blobs.isEmpty && renderer.current.maps.isEmpty)
        #expect(device.counters.resources == 0 && device.counters.resourceBytes == 0 && noViolations)
    }

    @Test func aRefusedMapLeavesNothingMapped() {
        let device = makeDevice()
        send(device, R.contextCreate(1, contextInit: 2))
        send(device, R.createBlob(2))
        clearReplies()
        send(device, R.mapBlob(2, at: 0))
        region.answer(refusing: true)
        #expect(delivered.map(R.type) == [0x1200])
        #expect(renderer.current.maps.isEmpty && device.counters.mappedBytes == 0)
        #expect(type(device, R.mapBlob(2, at: 0)) == nil, "the offset is free again")
        region.answer()
        #expect(delivered.map(R.type) == [0x1200, 0x1106] && noViolations)
    }

    // A fenced map waits for its fence and for the region both.
    @Test func aFencedMapWaitsForBoth() {
        let device = makeDevice()
        send(device, R.contextCreate(1, contextInit: 2))
        send(device, R.createBlob(2))
        clearReplies()
        send(device, R.mapBlob(2, at: 0, fence: 5))
        renderer.signal(1)
        #expect(delivered.isEmpty, "the region has not answered")
        region.answer()
        #expect(delivered.map(R.fence) == [5] && delivered.map(R.type) == [0x1106])
    }

    @Test func boundsWhatTheGuestSeesAtOnce() {
        let device = makeDevice(
            limits: GPULimits(
                resources: 8, resourceBytes: 1 << 20, contexts: 2, backingEntries: 8, requestBytes: 4096,
                mappedBytes: 32768))
        mapped(device, blob: 2, size: 32768)
        send(device, R.createBlob(3, size: 16384))
        #expect(type(device, R.mapBlob(3, at: 65536)) == 0x1201)
        #expect(device.counters.mappedBytes == 32768 && renderer.current.maps.count == 1)
        send(device, R.unmapBlob(2))
        region.answer()
        #expect(type(device, R.mapBlob(3, at: 65536)) == nil)
    }

    // Without a host-visible region there is nothing to map into.
    @Test func refusesAMapWithoutARegion() {
        let device = VirglDevice(renderer: renderer, width: 1280, height: 800, edid: nil)
        device.features = .offered
        send(device, R.contextCreate(1, contextInit: 2))
        send(device, R.createBlob(2))
        #expect(type(device, R.mapBlob(2, at: 0)) == 0x1200)
        let guest = R.createBlob(3, memory: 1, flags: 1, blob: 0, size: 16384, entries: [(TestRAM.base, 16384)])
        device.sharedMemory = region
        send(device, guest)
        #expect(type(device, R.mapBlob(3, at: 0)) == 0x1205, "guest memory is the guest's to map")
        #expect(region.current.operations.isEmpty)
    }

    // MARK: - Reset and stop

    // The guest's memory goes at once; what it saw of the Mac's goes once the region unmapped it, a map the region
    // had not answered too, and requests of the driver that starts again wait till then.
    @Test func aResetWaitsForTheRegionToUnmap() throws {
        let device = makeDevice()
        mapped(device, blob: 2, at: 0)
        mapped(device, blob: 3, at: 65536, size: 16384)
        send(device, R.createBlob(4, memory: 3, size: 16384, entries: [(TestRAM.base, 16384)]))
        send(device, R.mapBlob(4, at: 131072))
        clearReplies()
        device.reset()
        #expect(renderer.current.backings.isEmpty, "the guest's memory went at once")
        #expect(renderer.current.resets == 0 && device.isResetting)
        #expect(send(device, R.create2D(1)) == nil, "the next driver's request waits")
        region.answer()
        #expect(device.isResetting, "the late map is unmapped too")
        #expect(region.waitingCount == 1)
        region.answer()
        #expect(!device.isResetting && renderer.current.resets == 1)
        #expect(renderer.current.maps.isEmpty && region.current.mapped.isEmpty)
        #expect(delivered.map(R.type) == [0x1100], "only the next driver's request is answered")
        #expect(device.counters.mappedBytes == 0 && device.counters.resets == 1 && noViolations)
    }

    // The machine stopped, so nothing waits for the region.
    @Test func aStopLetsGoWithoutWaiting() {
        let device = makeDevice()
        mapped(device)
        // The guest may still see the memory as the renderer lets it go: a stopped machine reads nothing.
        renderer.region = nil
        device.stop()
        #expect(renderer.current.resets == 1 && renderer.current.maps.isEmpty)
        #expect(region.current.operations.last == .unmap(offset: 0, length: 32768))
        region.answer()
        #expect(renderer.current.violations.isEmpty && device.counters.mappedBytes == 0)
    }

    // MARK: - Contexts and capability sets

    // The device offers what the renderer fills; a context names one of them with CONTEXT_INIT.
    @Test func makesContextsOfTheOfferedCapsets() throws {
        renderer.update { $0.capsets[4] = (0, 160) }
        let device = makeDevice()
        #expect(device.capsets == [1, 2, 4])
        let third = try #require(send(device, R.request(R.header(0x0108) + R.words(2, 0))))
        #expect([UInt8](third[24..<36]) == R.words(4, 0, 160))
        #expect(type(device, R.contextCreate(1, contextInit: 2)) == 0x1100)
        #expect(type(device, R.contextCreate(2, contextInit: 4)) == 0x1100)
        #expect(type(device, R.contextCreate(3)) == 0x1100, "the renderer's default")
        #expect(renderer.current.contextCapsets == [1: 2, 2: 4, 3: 0])
        #expect(type(device, R.contextCreate(4, contextInit: 3)) == 0x1205, "not offered")
        #expect(type(device, R.contextCreate(4, contextInit: 0x102)) == 0x1205, "a flag beyond the capset")
        device.features.remove(.contextInit)
        #expect(type(device, R.contextCreate(4, contextInit: 2)) == 0x1205, "the driver did not take CONTEXT_INIT")
    }

    // MARK: - Fences per ring

    // Each ring signals on its own; the device's timeline keeps the guest's order apart from them.
    @Test func eachRingSignalsOnItsOwn() {
        let device = makeDevice()
        send(device, R.contextCreate(1, contextInit: 2))
        clearReplies()
        #expect(send(device, R.submit(1, [0], fence: 10, ring: 0)) == nil)
        #expect(send(device, R.submit(1, [0], fence: 11, ring: 1)) == nil)
        #expect(send(device, R.submit(1, [0], fence: 12)) == nil)
        #expect(send(device, R.submit(1, [0], fence: 13, ring: 1)) == nil)
        let made = renderer.current.contextFences.map { [UInt64($0.context), UInt64($0.ring), $0.fence] }
        #expect(made == [[1, 0, 10], [1, 1, 11], [1, 1, 13]], "the guest's own ids")
        #expect(renderer.current.fences == [1], "the device's own timeline")
        renderer.signal(13, context: 1, ring: 1)
        #expect(delivered.map(R.fence) == [11, 13], "ring 1 before ring 0 and the device's fence")
        renderer.signal(1)
        renderer.signal(10, context: 1, ring: 0)
        #expect(delivered.map(R.fence) == [11, 13, 12, 10])
        #expect(device.counters.pendingFences == 0 && !device.isWaitingForFences)
        #expect(device.counters.fencesCreated == 4 && device.counters.fencesCompleted == 4)
    }

    // A ring past 63, a context that does not exist or a fence the renderer refused claims no fence.
    @Test func aRingFenceItCannotMakeIsNotClaimed() {
        let device = makeDevice()
        send(device, R.contextCreate(1, contextInit: 2))
        clearReplies()
        send(device, R.submit(1, [0], fence: 20, ring: 64))
        send(device, R.submit(9, [0], fence: 21, ring: 0))
        renderer.update { $0.failing = [.fence] }
        send(device, R.submit(1, [0], fence: 22, ring: 0))
        #expect(delivered.map(R.fence) == [nil, nil, nil])
        #expect(delivered.map(R.type) == [0x1200, 0x1200, 0x1200])
        #expect(renderer.current.submitted.isEmpty == false, "the last one's work still ran")
        #expect(renderer.current.violations.isEmpty)
    }

    // Without CONTEXT_INIT the ring flag means nothing: the fence is the device's.
    @Test func aRingWithoutContextInitIsTheDevicesFence() {
        let device = makeDevice(features: .unnegotiated.union(.resourceBlob))
        send(device, R.contextCreate(1))
        clearReplies()
        send(device, R.submit(1, [0], fence: 30, ring: 3))
        #expect(renderer.current.contextFences.isEmpty && renderer.current.fences == [1])
        renderer.signal(1)
        #expect(delivered.map(R.fence) == [30])
    }

    // A context's ring fences go with it, so their replies go when it does.
    @Test func aDestroyedContextAnswersItsRings() {
        let device = makeDevice()
        send(device, R.contextCreate(1, contextInit: 2))
        send(device, R.contextCreate(2, contextInit: 2))
        clearReplies()
        send(device, R.submit(1, [0], fence: 40, ring: 0))
        send(device, R.submit(2, [0], fence: 41, ring: 0))
        send(device, R.request(R.header(0x0201, context: 1)))
        #expect(delivered.map(R.fence) == [40, nil])
        #expect(device.counters.pendingFences == 1, "the other context's still waits")
        device.reset()
        #expect(device.counters.pendingFences == 0 && !device.isWaitingForFences)
    }
}
