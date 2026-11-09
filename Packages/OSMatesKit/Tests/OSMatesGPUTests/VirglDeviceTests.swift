import Foundation
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesGPU

// The device over a renderer that records what it is asked, as the GPU's thread drives it.
@Suite struct VirglDeviceTests {
    typealias R = GPURequests
    typealias S = VirglStream

    let renderer = FakeGPURenderer()
    let ram = TestRAM()
    let replies = Collected()

    final class Collected: Sendable {
        let list = Mutex<[Data]>([])

        func withLock<T>(_ body: (inout [Data]) -> T) -> T {
            list.withLock { body(&$0) }
        }
    }

    func makeDevice(limits: GPULimits = .standard) -> VirglDevice {
        VirglDevice(
            renderer: renderer, width: 1920, height: 1080, edid: [UInt8](repeating: 1, count: 128), limits: limits)
    }

    // The reply when it comes at once; nil while it waits for a fence.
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

    func clearReplies() {
        replies.withLock { $0.removeAll() }
    }

    // MARK: - Display and capabilities

    @Test func tellsItsDisplayEDIDAndCapsets() throws {
        let device = makeDevice()
        let info = try #require(send(device, R.request(R.header(0x0100))))
        #expect(R.type(of: info) == 0x1101 && info.count == 408)
        #expect([UInt8](info[24..<48]) == R.words(0, 0, 1920, 1080, 1, 0))
        let edid = try #require(send(device, R.request(R.header(0x010A) + R.words(0, 0))))
        #expect(R.type(of: edid) == 0x1104 && edid.count == 1056 && edid[32] == 1)
        #expect(type(device, R.request(R.header(0x010A) + R.words(1, 0))) == 0x1202, "one scanout")

        let second = try #require(send(device, R.request(R.header(0x0108) + R.words(1, 0))))
        #expect([UInt8](second[24..<40]) == R.words(2, 2, 1408, 0))
        #expect(type(device, R.request(R.header(0x0108) + R.words(2, 0))) == 0x1205, "two capsets")
        let capset = try #require(send(device, R.request(R.header(0x0109) + R.words(2, 2))))
        #expect(R.type(of: capset) == 0x1103 && capset.count == 24 + 1408 && capset[24] == 2)
        #expect(type(device, R.request(R.header(0x0109) + R.words(2, 3))) == 0x1205, "a newer version")
        #expect(type(device, R.request(R.header(0x0109) + R.words(3, 0))) == 0x1205, "an unknown capset")
        renderer.update { $0.capsets[1] = (1, 1 << 20) }
        #expect(type(device, R.request(R.header(0x0109) + R.words(1, 1))) == 0x1205, "more than a capset holds")
    }

    // A driver without VIRTIO_GPU_F_VIRGL has the 2D commands only.
    @Test func refusesThe3DCommandsWithoutVirgl() {
        let device = makeDevice()
        device.acceptsVirgl = false
        #expect(type(device, R.request(R.header(0x0108) + R.words(0, 0))) == 0x1200)
        #expect(type(device, R.contextCreate(1)) == 0x1200)
        #expect(type(device, R.create3D(1)) == 0x1200)
        #expect(type(device, R.create2D(1)) == 0x1100)
        #expect(renderer.current.contexts.isEmpty)
    }

    @Test func eachQueueTakesItsOwnCommands() {
        let device = makeDevice()
        let cursor = R.request(R.header(0x0301) + R.words(0, 1, 1, 0, 0, 0, 0, 0))
        #expect(type(device, cursor, on: .control) == 0x1200)
        #expect(type(device, cursor, on: .cursor) == 0x1100)
        #expect(type(device, R.request(R.header(0x0100)), on: .cursor) == 0x1200)
    }

    // Linux asks for the EDID, then the display info, after a display event: the read is the display info's.
    @Test func tellsAChangedDisplayAndNotesItsRead() throws {
        let device = makeDevice()
        var reads = 0
        device.displayRead = { reads += 1 }
        let edid = [UInt8](repeating: 2, count: 128)
        device.setDisplay(width: 2560, height: 1600, edid: edid)
        let told = try #require(send(device, R.request(R.header(0x010A) + R.words(0, 0))))
        #expect(R.type(of: told) == 0x1104 && Array(told[32..<160]) == edid)
        #expect(reads == 0)
        let info = try #require(send(device, R.request(R.header(0x0100))))
        #expect([UInt8](info[24..<48]) == R.words(0, 0, 2560, 1600, 1, 0))
        #expect(reads == 1)
        send(device, R.request(R.header(0x0100)))
        #expect(reads == 1, "a display read once is not read again")
        device.setDisplay(width: 1280, height: 800, edid: nil)
        #expect(type(device, R.request(R.header(0x010A) + R.words(0, 0))) == 0x1200, "no EDID describes it")
    }

    // The display shows something new on a scanout, a flush of its resource, and the cursor's shape or place.
    @Test func countsWhatTheDisplayShows() {
        let device = makeDevice()
        var changes = 0
        device.frameChanged = { changes += 1 }
        send(device, R.create2D(1, width: 64, height: 32))
        send(device, R.create2D(2, format: 1, width: 32, height: 32))
        #expect(changes == 0 && device.frame == GPUFrame())
        send(device, R.request(R.header(0x0103) + R.words(0, 0, 64, 32, 0, 1)))
        #expect(changes == 1)
        send(device, R.request(R.header(0x0104) + R.words(0, 0, 64, 32, 1, 0)))
        send(device, R.request(R.header(0x0104) + R.words(0, 0, 32, 32, 2, 0)))
        #expect(changes == 2, "a flush of another resource shows nothing new")
        send(device, R.request(R.header(0x0300) + R.words(0, 5, 6, 0, 2, 0, 0, 0)), on: .cursor)
        send(device, R.request(R.header(0x0301) + R.words(0, 7, 8, 0, 0, 0, 0, 0)), on: .cursor)
        #expect(changes == 4)
        let scanout = GPUScanout(resource: 1, rectangle: GPURectangle(x: 0, y: 0, width: 64, height: 32))
        #expect(
            device.frame
                == GPUFrame(scanout: scanout, cursor: GPUFrame.Cursor(resource: 2, x: 7, y: 8, width: 32, height: 32)))
        send(device, R.request(R.header(0x0103) + R.words(0, 0, 0, 0, 0, 0)))
        #expect(changes == 5 && device.frame == GPUFrame(), "no cursor shows without a scanout")
    }

    // A capture reads the display at the size it asks for; without a scanout the display is black.
    @Test func readsTheDisplayAtTheSizeAskedFor() throws {
        let device = makeDevice()
        let black = try #require(device.read(width: 4, height: 2))
        #expect(black.bytes == Data(count: 32) && black.bytesPerRow == 16 && renderer.current.reads.isEmpty)
        send(device, R.create2D(1, width: 64, height: 32))
        send(device, R.request(R.header(0x0103) + R.words(0, 0, 64, 32, 0, 1)))
        let pixels = try #require(device.read(width: 128, height: 64))
        #expect(pixels.width == 128 && pixels.height == 64 && pixels.bytes.prefix(4) == Data([0x40, 0x80, 0xC0, 0xFF]))
        let read = try #require(renderer.current.reads.last)
        #expect(read.frame == device.frame && read.width == 128 && read.height == 64)
        #expect(device.read(width: 0, height: 64) == nil && device.read(width: 1 << 15, height: 64) == nil)
        renderer.update { $0.failing = [.read] }
        #expect(device.read(width: 128, height: 64) == nil && device.counters.rendererErrors == 1)
    }

    // MARK: - 2D

    // Linux's console: a framebuffer in guest pages, transferred and flushed on the scanout.
    @Test func servesTheConsolesFramebuffer() throws {
        let device = makeDevice()
        #expect(type(device, R.create2D(1)) == 0x1100)
        #expect(type(device, R.attach(1, [(TestRAM.base, 4096), (TestRAM.base + 8192, 4096)])) == 0x1100)
        #expect(renderer.current.backings[1] == [4096, 4096])
        #expect(type(device, R.request(R.header(0x0103) + R.words(0, 0, 64, 32, 0, 1))) == 0x1100)
        #expect(device.scanout == GPUScanout(resource: 1, rectangle: GPURectangle(x: 0, y: 0, width: 64, height: 32)))
        let transfer = R.request(R.header(0x0105) + R.words(0, 0, 64, 32) + R.bytes(UInt64(0)) + R.words(1, 0))
        #expect(type(device, transfer) == 0x1100)
        let done = try #require(renderer.current.transfers.last)
        #expect(done.context == 0 && done.toHost)
        #expect(done.transfer.box == GPUBox(x: 0, y: 0, z: 0, width: 64, height: 32, depth: 1))
        #expect(type(device, R.request(R.header(0x0104) + R.words(0, 0, 64, 32, 1, 0))) == 0x1100)
        #expect(device.counters.flushes == 1)
        #expect(renderer.current.resources[1]?.flags == 1, "the first row is the top")
        #expect(device.counters.resourceBytes == 64 * 32 * 4)
    }

    @Test func refusesWhatDoesNotFit() {
        let device = makeDevice()
        #expect(type(device, R.create2D(0)) == 0x1203, "resource 0")
        #expect(type(device, R.create2D(1, format: 9)) == 0x1205, "an unknown format")
        #expect(type(device, R.create2D(1, width: 16385)) == 0x1205)
        #expect(type(device, R.create2D(1, width: 0xFFFF_FFFF, height: 0xFFFF_FFFF)) == 0x1205)
        #expect(type(device, R.create2D(1)) == 0x1100)
        #expect(type(device, R.create2D(1)) == 0x1203, "the resource exists")
        let transfer = R.request(R.header(0x0105) + R.words(0, 0, 64, 32) + R.bytes(UInt64(0)) + R.words(1, 0))
        #expect(type(device, transfer) == 0x1200, "no backing")
        #expect(type(device, R.attach(1, [(0x9000_0000, 4096)])) == 0x1205, "outside RAM")
        #expect(type(device, R.attach(1, [(TestRAM.base, 0)])) == 0x1205, "nothing but empty entries")
        #expect(type(device, R.attach(1, [(UInt64.max - 10, 4096)])) == 0x1205, "an address that wraps")
        #expect(type(device, R.attach(2, [(TestRAM.base, 4096)])) == 0x1203)
        #expect(type(device, R.attach(1, [(TestRAM.base, 4096)])) == 0x1100)
        #expect(type(device, R.attach(1, [(TestRAM.base, 4096)])) == 0x1200, "a second backing")
        let wider = R.request(R.header(0x0105) + R.words(1, 0, 64, 32) + R.bytes(UInt64(0)) + R.words(1, 0))
        #expect(type(device, wider) == 0x1205)
        let wraps = R.request(R.header(0x0105) + R.words(0xFFFF_FFFF, 0, 2, 1) + R.bytes(UInt64(0)) + R.words(1, 0))
        #expect(type(device, wraps) == 0x1205)
        #expect(type(device, R.request(R.header(0x0103) + R.words(0, 0, 65, 32, 0, 1))) == 0x1205)
        #expect(type(device, R.request(R.header(0x0103) + R.words(0, 0, 0, 0, 0, 1))) == 0x1205, "an empty rectangle")
        #expect(type(device, R.request(R.header(0x0103) + R.words(0, 0, 64, 32, 1, 1))) == 0x1202)
        #expect(type(device, R.request(R.header(0x0103) + R.words(0, 0, 64, 32, 0, 9))) == 0x1203)
        #expect(type(device, R.request(R.header(0x0104) + R.words(0, 0, 64, 32, 9, 0))) == 0x1203)
        #expect(renderer.current.violations.isEmpty)
    }

    // The renderer lets go of a backing before its resource goes, and the scanout and cursor of it go too.
    @Test func unreferencingDetachesFirstAndForgetsTheScanout() {
        let device = makeDevice()
        send(device, R.create2D(1))
        send(device, R.attach(1, [(TestRAM.base, 8192)]))
        send(device, R.request(R.header(0x0103) + R.words(0, 0, 64, 32, 0, 1)))
        #expect(type(device, R.request(R.header(0x0300) + R.words(0, 5, 5, 0, 1, 0, 0, 0)), on: .cursor) == 0x1100)
        #expect(device.cursor?.resource == 1)
        #expect(type(device, R.request(R.header(0x0102) + R.words(1, 0))) == 0x1100)
        #expect(device.scanout == nil && device.cursor == nil)
        #expect(renderer.current.resources.isEmpty && renderer.current.backings.isEmpty)
        #expect(renderer.current.violations.isEmpty)
        let counters = device.counters
        #expect(counters.resources == 0 && counters.resourceBytes == 0 && counters.backingEntries == 0)
        #expect(type(device, R.request(R.header(0x0102) + R.words(1, 0))) == 0x1203)
        #expect(type(device, R.request(R.header(0x0300) + R.words(0, 5, 5, 0, 9, 0, 0, 0)), on: .cursor) == 0x1203)
    }

    // MARK: - 3D

    @Test func runsAContextsCommands() throws {
        let device = makeDevice()
        #expect(type(device, R.contextCreate(1, name: "kmscube")) == 0x1100)
        #expect(renderer.current.contexts[1] == Data("kmscube".utf8))
        #expect(type(device, R.create3D(5)) == 0x1100)
        #expect(type(device, R.request(R.header(0x0202, context: 1) + R.words(5, 0))) == 0x1100)
        #expect(renderer.current.attachments == [[1, 5]])
        #expect(type(device, R.submit(1, [0x0008_0101, 1, 2, 3])) == 0x1100)
        let submitted = try #require(renderer.current.submitted.last)
        #expect(submitted.context == 1 && submitted.commands == Data(R.words(0x0008_0101, 1, 2, 3)))
        #expect(type(device, R.attach(5, [(TestRAM.base, 4096)])) == 0x1100)
        #expect(type(device, R.transfer3D(5, box: [0, 0, 0, 64, 32, 1], context: 1)) == 0x1100)
        #expect(type(device, R.transfer3D(5, box: [0, 0, 0, 64, 32, 1], context: 1, toHost: false)) == 0x1100)
        #expect(renderer.current.transfers.map(\.toHost) == [true, false])
        #expect(type(device, R.request(R.header(0x0203, context: 1) + R.words(5, 0))) == 0x1100)
        #expect(type(device, R.request(R.header(0x0201, context: 1))) == 0x1100)
        #expect(renderer.current.contexts.isEmpty && renderer.current.attachments.isEmpty)
        #expect(renderer.current.violations.isEmpty)
    }

    @Test func refusesContextsItCannotHave() {
        let device = makeDevice(
            limits: GPULimits(
                resources: 8, resourceBytes: 1 << 20, contexts: 2, backingEntries: 8, requestBytes: 4096,
                subContexts: 8, objects: 64, shaderBytes: 1 << 16))
        #expect(type(device, R.contextCreate(0)) == 0x1204, "context 0 is the device's")
        #expect(type(device, R.contextCreate(1, contextInit: 1)) == 0x1205, "CONTEXT_INIT is not offered")
        #expect(type(device, R.contextCreate(1)) == 0x1100)
        #expect(type(device, R.contextCreate(1)) == 0x1204, "the context exists")
        #expect(type(device, R.contextCreate(2)) == 0x1100)
        #expect(type(device, R.contextCreate(3)) == 0x1201, "the limit")
        #expect(type(device, R.request(R.header(0x0201, context: 9))) == 0x1204)
        #expect(type(device, R.submit(9, [0])) == 0x1204)
        #expect(type(device, R.request(R.header(0x0202, context: 9) + R.words(1, 0))) == 0x1204)
        #expect(type(device, R.request(R.header(0x0202, context: 1) + R.words(9, 0))) == 0x1203)
        #expect(type(device, R.transfer3D(1, box: [0, 0, 0, 1, 1, 1], context: 9)) == 0x1204)
        renderer.update { $0.failing = [.context] }
        #expect(type(device, R.request(R.header(0x0201, context: 2))) == 0x1100)
        #expect(type(device, R.contextCreate(2)) == 0x1200)
        #expect(device.counters.rendererErrors == 1 && device.counters.contexts == 1)
    }

    // Shapes no renderer takes, and sizes whose product a guest's 32-bit fields would overflow.
    @Test func boundsAResourceBeforeTheRendererMakesIt() {
        let device = makeDevice()
        #expect(type(device, R.create3D(1, target: 9)) == 0x1205)
        #expect(type(device, R.create3D(1, samples: 17)) == 0x1205)
        #expect(type(device, R.create3D(1, lastLevel: 15)) == 0x1205)
        #expect(type(device, R.create3D(1, width: 16385)) == 0x1205)
        #expect(type(device, R.create3D(1, depth: 2049)) == 0x1205)
        #expect(type(device, R.create3D(1, arraySize: 0)) == 0x1205)
        #expect(type(device, R.create3D(1, target: 0, width: 0)) == 0x1205, "an empty buffer")
        #expect(type(device, R.create3D(1, target: 0, width: 4096, height: 2)) == 0x1205, "a buffer is one row")
        let largest = R.create3D(1, target: 7, width: 16384, height: 16384, depth: 2048, arraySize: 2048, samples: 16)
        #expect(type(device, largest) == 0x1201, "the largest of every field, 2^59 bytes")
        #expect(type(device, R.create3D(1, target: 3, width: 4096, height: 4096, depth: 64)) == 0x1201)
        #expect(renderer.current.resources.isEmpty, "the renderer never saw them")
        #expect(type(device, R.create3D(1, target: 0, format: 64, bind: 1 << 4, width: 1 << 20, height: 1)) == 0x1100)
        #expect(device.counters.resourceBytes == 1 << 20)
    }

    // The renderer's row size replaces the largest one once it made the resource.
    @Test func countsResourcesAgainstTheirBudget() {
        renderer.update { $0.bytesPerTexel = 32 }
        let device = makeDevice(
            limits: GPULimits(
                resources: 3, resourceBytes: 40 << 20, contexts: 2, backingEntries: 8, requestBytes: 4096,
                subContexts: 8, objects: 64, shaderBytes: 1 << 16))
        #expect(type(device, R.create3D(1, width: 1024, height: 1024)) == 0x1100)
        #expect(device.counters.resourceBytes == 32 << 20)
        #expect(type(device, R.create3D(2, width: 512, height: 1024)) == 0x1201, "16 MiB, and 8 left")
        #expect(renderer.current.resources[2] == nil, "made and let go")
        #expect(type(device, R.create3D(2, width: 256, height: 1024)) == 0x1100)
        #expect(device.counters.resourceBytes == 40 << 20)
        #expect(type(device, R.create3D(3, width: 1, height: 1)) == 0x1201, "the budget is spent")
        send(device, R.request(R.header(0x0102) + R.words(2, 0)))
        #expect(type(device, R.create3D(3, width: 1, height: 1)) == 0x1100)
        #expect(type(device, R.create3D(4, width: 1, height: 1)) == 0x1100)
        #expect(type(device, R.create3D(5, width: 1, height: 1)) == 0x1201, "three resources at most")
        send(device, R.request(R.header(0x0102) + R.words(4, 0)))
        renderer.update { $0.failing = [.resource] }
        #expect(type(device, R.create3D(5, width: 1, height: 1)) == 0x1200)
        #expect(device.counters.rendererErrors == 1 && device.counters.resources == 2)
    }

    // Each level by its own sides, in whole blocks of its format.
    @Test func mipmapsLayersAndBlocksCountInASize() {
        let plain = GPUResourceDescription(resource: 1, target: 2, format: 1, bind: 2, width: 100, height: 10)
        #expect(VirglDevice.bytes(of: plain, rowBytes: 400) == 4000)
        var mipmapped = plain
        mipmapped.lastLevel = 3
        #expect(VirglDevice.bytes(of: mipmapped, rowBytes: 400) == 4000 + 200 * 5 + 100 * 2 + 48)
        #expect(VirglDevice.largestBytes(of: mipmapped) == (1000 + 250 + 50 + 12) * 32)
        var narrow = GPUResourceDescription(resource: 1, target: 2, format: 67, bind: 2, width: 8, height: 1)
        narrow.lastLevel = 3
        #expect(VirglDevice.bytes(of: narrow, rowBytes: 32) == 32 + 16 + 8 + 4)
        var layered = plain
        layered.target = 7
        layered.arraySize = 6
        layered.samples = 4
        #expect(VirglDevice.bytes(of: layered, rowBytes: 400) == 4000 * 6 * 4)
        var cube = plain
        cube.target = 4
        #expect(VirglDevice.bytes(of: cube, rowBytes: 400) == 4000 * 6, "six faces")
        var volume = plain
        volume.target = 3
        volume.depth = 8
        volume.lastLevel = 1
        #expect(VirglDevice.bytes(of: volume, rowBytes: 400) == 4000 * 8 + 1000 * 4)
        // DXT1: 8 bytes for 4 by 4 texels, and a whole block for each level under it.
        var compressed = GPUResourceDescription(resource: 1, target: 2, format: 105, bind: 8, width: 8, height: 8)
        compressed.lastLevel = 3
        #expect(VirglDevice.bytes(of: compressed, rowBytes: 16) == 32 + 8 + 8 + 8)
        var planar = plain
        planar.format = 166
        #expect(VirglDevice.bytes(of: planar, rowBytes: 100) == nil, "NV12's planes")
        var buffer = plain
        buffer.target = 0
        #expect(VirglDevice.bytes(of: buffer, rowBytes: 100) == 100)
        #expect(VirglDevice.largestBytes(of: plain) == 100 * 32 * 10)
    }

    @Test func boundsBackingEntriesOfAllResources() {
        let device = makeDevice(
            limits: GPULimits(
                resources: 8, resourceBytes: 1 << 24, contexts: 2, backingEntries: 3, requestBytes: 4096,
                subContexts: 8, objects: 64, shaderBytes: 1 << 16))
        send(device, R.create2D(1))
        send(device, R.create2D(2))
        let three = R.attach(1, [(TestRAM.base, 4096), (TestRAM.base + 4096, 0), (TestRAM.base, 4096)])
        #expect(type(device, three) == 0x1100)
        #expect(device.counters.backingEntries == 2, "an empty entry is left out")
        #expect(type(device, R.attach(2, [(TestRAM.base, 4096), (TestRAM.base, 4096)])) == 0x1201)
        #expect(type(device, R.request(R.header(0x0107) + R.words(1, 0))) == 0x1100)
        #expect(type(device, R.attach(2, [(TestRAM.base, 4096), (TestRAM.base, 4096)])) == 0x1100)
        renderer.update { $0.failing = [.backing] }
        #expect(type(device, R.attach(1, [(TestRAM.base, 4096)])) == 0x1200)
        #expect(device.counters.backingEntries == 2)
        #expect(renderer.current.violations.isEmpty)
    }

    // By the gallium target: a buffer's one row, a 2D level, a cube's six faces, an array's layers.
    @Test func boundsATransfersBoxByItsResourceAndLevel() {
        let device = makeDevice()
        func box(_ id: UInt32, _ box: [UInt32], level: UInt32 = 0) -> UInt32? {
            type(device, R.transfer3D(id, box: box, level: level))
        }
        send(device, R.create3D(1, target: 0, format: 64, bind: 1 << 4, width: 4096, height: 1))
        send(device, R.create3D(2, width: 64, height: 32, lastLevel: 6))
        send(device, R.create3D(3, target: 4, width: 16, height: 16, arraySize: 6))
        send(device, R.create3D(4, target: 7, width: 16, height: 16, arraySize: 4))
        for id: UInt32 in 1...4 {
            send(device, R.attach(id, [(TestRAM.base, 65536)]))
        }
        #expect(box(1, [0, 0, 0, 4096, 1, 1]) == 0x1100)
        #expect(box(1, [1, 0, 0, 4096, 1, 1]) == 0x1205)
        #expect(box(1, [0, 0, 0, 1, 2, 1]) == 0x1205)
        #expect(box(2, [0, 0, 0, 64, 32, 1]) == 0x1100)
        #expect(box(2, [0, 0, 0, 32, 16, 1], level: 1) == 0x1100)
        #expect(box(2, [0, 0, 0, 33, 16, 1], level: 1) == 0x1205)
        #expect(box(2, [0, 0, 0, 1, 1, 1], level: 7) == 0x1205, "past the last level")
        #expect(box(2, [0, 0, 0, 1, 1, 1], level: 0xFFFF_FFFF) == 0x1205)
        #expect(box(3, [0, 0, 5, 16, 16, 1]) == 0x1100)
        #expect(box(3, [0, 0, 6, 16, 16, 1]) == 0x1205)
        #expect(box(4, [0, 0, 3, 16, 16, 1]) == 0x1100)
        #expect(box(4, [0, 0, 0xFFFF_FFFF, 16, 16, 2]) == 0x1205, "a layer that wraps")
        #expect(box(9, [0, 0, 0, 1, 1, 1]) == 0x1203)
    }

    // A host OpenGL error ends the context that caused it: the renderer sees none of its later streams.
    @Test func countsAContextTheRendererGaveUp() {
        let device = makeDevice()
        send(device, R.contextCreate(1, name: "es3probe"))
        renderer.update { $0.failing = [.submit] }
        #expect(type(device, R.submit(1, [1, 2])) == 0x1205)
        renderer.update { $0.failing = [] }
        #expect(type(device, R.submit(1, [1, 2])) == 0x1200)
        #expect(renderer.current.submitted.isEmpty)
        #expect(device.counters.rendererErrors == 1 && device.counters.lostContexts == 1)
        #expect(type(device, R.submit(1, [])) == 0x1100, "an empty stream reaches no renderer")
    }

    // MARK: - Command streams

    func limitedDevice(subContexts: Int = 8, objects: Int = 64, shaderBytes: Int = 1 << 16) -> VirglDevice {
        makeDevice(
            limits: GPULimits(
                resources: 8, resourceBytes: 1 << 20, contexts: 4, backingEntries: 8, requestBytes: 1 << 16,
                subContexts: subContexts, objects: objects, shaderBytes: shaderBytes))
    }

    // A blend state, a destroy, and a shader whose text is `words` long and declares `length` bytes.
    func object(_ handle: UInt32) -> [UInt32] { S.command(1, 1, [handle] + [UInt32](repeating: 0, count: 10)) }
    func destroy(_ handle: UInt32) -> [UInt32] { S.command(3, 1, [handle]) }
    func shader(_ handle: UInt32, length: UInt32, words: Int, tokens: UInt32 = 8, type: UInt32 = 1) -> [UInt32] {
        S.command(1, 4, [handle, type, length, tokens, 0] + [UInt32](repeating: 0x2020_2020, count: words))
    }

    // A handle used again replaces its object, and a sub-context's objects go with it.
    @Test func countsWhatAContextsStreamsMake() {
        let device = limitedDevice()
        send(device, R.contextCreate(1))
        #expect(device.counters.subContexts == 1)
        #expect(type(device, R.submit(1, object(1) + object(2) + object(3) + destroy(2) + object(1))) == 0x1100)
        #expect(device.counters.objects == 2)
        #expect(type(device, R.submit(1, destroy(9) + S.command(28, 0, [5]))) == 0x1100, "nothing to go or switch to")
        let sub = S.command(29, 0, [4]) + object(1) + object(5) + S.command(28, 0, [0]) + object(6)
        #expect(type(device, R.submit(1, sub)) == 0x1100)
        #expect(device.counters.subContexts == 2 && device.counters.objects == 5)
        #expect(type(device, R.submit(1, S.command(30, 0, [4]) + S.command(30, 0, [0]))) == 0x1100)
        #expect(device.counters.subContexts == 1 && device.counters.objects == 3, "sub-context 0 stays")
        #expect(type(device, R.submit(1, [0x0008_0101, 7])) == 0x1100, "a command past the stream's end")
        #expect(device.counters.objects == 3)
        send(device, R.request(R.header(0x0201, context: 1)))
        #expect(device.counters.holdings == VirglHoldings.Totals())
    }

    // The renderer never sees a stream that would pass a limit, and the context that sent it draws no more.
    @Test func refusesAStreamPastItsLimits() {
        let device = limitedDevice(subContexts: 3, objects: 4)
        send(device, R.contextCreate(1))
        send(device, R.contextCreate(2))
        #expect(type(device, R.submit(1, object(1) + object(2) + object(3))) == 0x1100)
        #expect(type(device, R.submit(2, object(1) + destroy(1) + object(2) + object(3))) == 0x1201)
        #expect(renderer.current.submitted.count == 1)
        #expect(device.counters.objects == 3 && device.counters.lostContexts == 1)
        #expect(type(device, R.submit(2, destroy(9))) == 0x1200, "a lost context")
        #expect(type(device, R.submit(1, destroy(3) + object(4) + object(5))) == 0x1100, "one let go first")
        #expect(type(device, R.submit(1, S.command(29, 0, [1]))) == 0x1100)
        #expect(type(device, R.contextCreate(3)) == 0x1201, "three GL contexts")
        #expect(type(device, R.submit(1, S.command(29, 0, [2]))) == 0x1201)
        #expect(device.counters.subContexts == 3)
    }

    // A new shader charges its declared text, a long one that much again until its last part comes.
    @Test func boundsShaderText() {
        let device = limitedDevice(shaderBytes: 4096)
        send(device, R.contextCreate(1))
        #expect(type(device, R.submit(1, shader(1, length: 30, words: 8))) == 0x1100)
        #expect(device.counters.shaderBytes == 32)
        let long = shader(2, length: 1024, words: 2) + shader(2, length: 1 << 31 | 8, words: 100)
        #expect(type(device, R.submit(1, long)) == 0x1100)
        #expect(device.counters.shaderBytes == 32 + 1024 * 2)
        #expect(type(device, R.submit(1, shader(2, length: 1 << 31 | 408, words: 154))) == 0x1100)
        #expect(device.counters.shaderBytes == 32 + 1024, "the last part came")
        #expect(type(device, R.submit(1, shader(1, length: 3072, words: 768))) == 0x1100, "replaces the 32")
        #expect(device.counters.shaderBytes == 4096)
        #expect(type(device, R.submit(1, shader(3, length: 4, words: 1))) == 0x1201)
        #expect(device.counters.shaderBytes == 4096 && device.counters.objects == 2)

        send(device, R.contextCreate(2))
        #expect(type(device, R.submit(2, shader(1, length: 1 << 24 + 4, words: 1))) == 0x1205, "more than Mesa writes")
        send(device, R.contextCreate(3))
        #expect(type(device, R.submit(3, shader(1, length: 4, words: 1, tokens: 1 << 24 + 1))) == 0x1205)
        #expect(renderer.current.submitted.count == 4)
    }

    // vrend keeps a transform feedback object for each set of streamout targets until a target in it goes.
    @Test func streamoutBindingsCountAsObjects() {
        let device = limitedDevice()
        send(device, R.contextCreate(1))
        let target = S.command(1, 10, [7, 1, 0, 64])
        let bindings = S.command(25, 0, [0, 7]) + S.command(25, 0, [0, 7, 0]) + S.command(25, 0, [0, 0])
        let again = S.command(25, 0, [0, 7]) + S.command(25, 0, [0])
        #expect(type(device, R.submit(1, target + bindings + again)) == 0x1100)
        #expect(device.counters.objects == 4)
        #expect(type(device, R.submit(1, destroy(7))) == 0x1100)
        #expect(device.counters.objects == 1, "the set of no targets stays")
    }

    // What a stream made stays counted when the renderer stops partway, until the guest destroys the context.
    @Test func aFailedStreamKeepsWhatItMade() {
        let device = limitedDevice()
        send(device, R.contextCreate(1))
        renderer.update { $0.failing = [.submit] }
        let stream = object(1) + object(2) + destroy(1) + shader(3, length: 64, words: 16)
        #expect(type(device, R.submit(1, stream)) == 0x1205)
        #expect(device.counters.objects == 3 && device.counters.shaderBytes == 64)
        send(device, R.request(R.header(0x0201, context: 1)))
        #expect(device.counters.holdings == VirglHoldings.Totals())
    }

    @Test func keepsANamePrintable() {
        #expect(VirglDevice.printable(Data([0x41, 0x0A, 0x1B, 0xFF, 0x42])) == "A???B")
        #expect(VirglDevice.printable(Data(repeating: 0x41, count: 200)).count == 64)
    }

    // MARK: - Fences

    // The host finishes the third fence first: the replies still go in the guest's order, all three at once.
    @Test func fencesCompleteInTheGuestsOrder() throws {
        let device = makeDevice()
        send(device, R.contextCreate(1))
        let first = 1 << 40 as UInt64
        for (index, fence) in [first, first + 1, first + 2].enumerated() {
            #expect(send(device, R.submit(1, [UInt32(index)], fence: fence)) == nil, "it waits")
        }
        #expect(type(device, R.request(R.header(0x0100))) == 0x1101, "a request without a fence goes at once")
        #expect(renderer.current.fences == [1, 2, 3], "the renderer's own 32-bit ids")
        #expect(device.counters.pendingFences == 3)
        clearReplies()
        renderer.signal(3)
        let fences = replies.withLock { $0.map(R.fence) }
        #expect(fences == [first, first + 1, first + 2])
        renderer.signal(1)
        #expect(replies.withLock { $0.count } == 3, "an earlier fence signalled late changes nothing")
        #expect(device.counters.fencesCreated == 3 && device.counters.fencesCompleted == 3)
        #expect(device.counters.pendingFences == 0 && !device.isWaitingForFences)
    }

    @Test func aFenceWaitsOnlyForItsOwnAndEarlierWork() {
        let device = makeDevice()
        send(device, R.contextCreate(1))
        clearReplies()
        for fence: UInt64 in 10...13 {
            send(device, R.submit(1, [0], fence: fence))
        }
        renderer.signal(2)
        #expect(replies.withLock { $0.map(R.fence) } == [10, 11])
        renderer.signal(4)
        #expect(replies.withLock { $0.map(R.fence) } == [10, 11, 12, 13])
    }

    // The renderer's ids wrap past 2^32 and skip 0; order still holds.
    @Test func fenceIdsWrap() {
        let device = makeDevice()
        device.lastFence = UInt32.max - 1
        send(device, R.contextCreate(1))
        clearReplies()
        for fence: UInt64 in 1...3 {
            send(device, R.submit(1, [0], fence: fence))
        }
        #expect(renderer.current.fences == [UInt32.max, 1, 2])
        renderer.signal(UInt32.max)
        #expect(replies.withLock { $0.map(R.fence) } == [1])
        renderer.signal(2)
        #expect(replies.withLock { $0.map(R.fence) } == [1, 2, 3])
    }

    // A fenced request that fails, or comes undecoded, still waits for the fences before it.
    @Test func refusalsKeepTheirPlaceAmongFences() {
        let device = makeDevice()
        send(device, R.contextCreate(1))
        clearReplies()
        send(device, R.submit(1, [0], fence: 1))
        send(device, R.create2D(0, fence: 2))
        device.refuse(GPURequest.Header(type: 0x0208, flags: 1, fence: 3), with: GPUResponse.unspecified) { reply in
            replies.withLock { $0.append(reply) }
        }
        renderer.update { $0.failing = [.fence] }
        send(device, R.submit(1, [0], fence: 4))
        #expect(replies.withLock { $0.isEmpty })
        renderer.signal(3)
        let delivered = replies.withLock { $0 }
        #expect(delivered.map(R.fence) == [1, 2, 3, nil], "the last claims no fence the renderer did not make")
        #expect(delivered.map(R.type) == [0x1100, 0x1203, 0x1200, 0x1200])
    }

    // MARK: - Reset

    // The renderer lets go of every backing before it drops its resources; replies still waiting are not the guest's.
    @Test func aResetLetsGoOfEverything() {
        let device = makeDevice()
        send(device, R.contextCreate(1))
        send(device, R.create2D(1))
        send(device, R.create3D(2))
        send(device, R.attach(1, [(TestRAM.base, 4096)]))
        send(device, R.attach(2, [(TestRAM.base, 4096)]))
        send(device, R.request(R.header(0x0103) + R.words(0, 0, 64, 32, 0, 1)))
        send(device, R.submit(1, [0], fence: 7))
        let delivered = replies.withLock { $0.count }
        device.reset()
        #expect(renderer.current.violations.isEmpty)
        #expect(renderer.current.resets == 1 && renderer.current.resources.isEmpty && renderer.current.backings.isEmpty)
        #expect(device.scanout == nil && !device.isWaitingForFences)
        let counters = device.counters
        #expect(counters.resources == 0 && counters.contexts == 0 && counters.backingEntries == 0)
        #expect(counters.resourceBytes == 0 && counters.pendingFences == 0 && counters.resets == 1)
        renderer.signal(1)
        #expect(replies.withLock { $0.count } == delivered, "the fenced reply was dropped")
        #expect(type(device, R.create2D(1)) == 0x1100, "the guest starts again with the same ids")
        #expect(type(device, R.contextCreate(1)) == 0x1100)
    }
}
