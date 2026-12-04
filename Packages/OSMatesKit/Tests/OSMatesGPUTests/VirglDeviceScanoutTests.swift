import Foundation
import Metal
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesGPU

// ADR-0188 with 3D on (ADR-0193): a scanout for each display, with its own size, EDID and part of a resource; a flush
// reaches the scanouts its rectangle meets, and the cursor shows on the scanout it names.
@Suite struct VirglDeviceScanoutTests {
    typealias R = GPURequests

    let renderer = FakeGPURenderer()
    let ram = TestRAM()
    let changes = Changes()

    final class Changes: Sendable {
        let list = Mutex<[(scanout: Int, change: GPUDisplayChange)]>([])

        func take(_ scanout: Int, _ change: GPUDisplayChange) {
            list.withLock { $0.append((scanout, change)) }
        }

        // What came since the last call.
        func taken() -> [(scanout: Int, change: GPUDisplayChange)] {
            list.withLock { list in
                defer { list.removeAll() }
                return list
            }
        }
    }

    func makeDevice() -> VirglDevice {
        let device = VirglDevice(
            renderer: renderer,
            displays: [
                GPUDisplay(width: 1920, height: 1080, edid: [UInt8](repeating: 1, count: 128)),
                GPUDisplay(width: 1280, height: 800, edid: [UInt8](repeating: 2, count: 128)),
            ])
        let changes = changes
        device.displayChanged = { changes.take($0, $1) }
        return device
    }

    @discardableResult
    func send(_ device: VirglDevice, _ request: GPURequest, on queue: GPUQueue = .control) -> Data? {
        let reply = Mutex<Data?>(nil)
        device.execute(request, on: queue, backing: ram.regions(of: request)) { data in reply.withLock { $0 = data } }
        return reply.withLock { $0 }
    }

    func type(_ device: VirglDevice, _ request: GPURequest, on queue: GPUQueue = .control) -> UInt32? {
        send(device, request, on: queue).map(R.type)
    }

    static func setScanout(_ scanout: UInt32, resource: UInt32, x: UInt32 = 0, width: UInt32, height: UInt32)
        -> GPURequest
    {
        R.request(R.header(0x0103) + R.words(x, 0, width, height, scanout, resource))
    }

    static func flush(_ resource: UInt32, x: UInt32, width: UInt32, height: UInt32) -> GPURequest {
        R.request(R.header(0x0104) + R.words(x, 0, width, height, resource, 0))
    }

    // B8G8R8X8, as `R.create2D` makes a resource.
    static func scanout(_ resource: UInt32, x: UInt32 = 0, width: UInt32, height: UInt32) -> GPUScanout {
        GPUScanout(resource: resource, rectangle: GPURectangle(x: x, y: 0, width: width, height: height), format: 2)
    }

    // Side by side from scanout 0 at the origin, each with its EDID; one past the count has none.
    @Test func tellsEachScanoutsSizeAndEDID() throws {
        let device = makeDevice()
        let info = try #require(send(device, R.request(R.header(0x0100))))
        #expect([UInt8](info[24..<48]) == R.words(0, 0, 1920, 1080, 1, 0))
        #expect([UInt8](info[48..<72]) == R.words(1920, 0, 1280, 800, 1, 0))
        #expect(info[72..<96].allSatisfy { $0 == 0 }, "the third slot is off")
        let second = try #require(send(device, R.request(R.header(0x010A) + R.words(1, 0))))
        #expect(R.type(of: second) == 0x1104 && second[32] == 2)
        #expect(type(device, R.request(R.header(0x010A) + R.words(2, 0))) == 0x1202)
        var reads = 0
        device.displayRead = { reads += 1 }
        device.setDisplay(GPUDisplay(width: 2560, height: 1600, edid: nil), scanout: 1)
        device.setDisplay(GPUDisplay(width: 640, height: 480, edid: nil), scanout: 2)
        let changed = try #require(send(device, R.request(R.header(0x0100))))
        #expect([UInt8](changed[24..<72]) == R.words(0, 0, 1920, 1080, 1, 0) + R.words(1920, 0, 2560, 1600, 1, 0))
        #expect(reads == 1 && device.displays.count == 2, "a scanout the device lacks keeps nothing")
        #expect(type(device, R.request(R.header(0x010A) + R.words(1, 0))) == 0x1200, "no EDID describes it")
    }

    @Test func showsAResourceOnEachScanout() {
        let device = makeDevice()
        send(device, R.create2D(1, width: 64, height: 32))
        send(device, R.create2D(2, width: 32, height: 32))
        #expect(type(device, Self.setScanout(0, resource: 1, width: 64, height: 32)) == 0x1100)
        #expect(type(device, Self.setScanout(1, resource: 2, width: 32, height: 32)) == 0x1100)
        #expect(type(device, Self.setScanout(2, resource: 2, width: 32, height: 32)) == 0x1202)
        #expect(device.scanouts == [Self.scanout(1, width: 64, height: 32), Self.scanout(2, width: 32, height: 32)])
        #expect(device.frame(of: 1).scanout?.resource == 2 && device.frame(of: 2) == GPUFrame())
        let told = changes.taken()
        #expect(told.map(\.scanout) == [0, 1])
        #expect(told.map(\.change) == [.scanout(device.scanouts[0]), .scanout(device.scanouts[1])])
        #expect(type(device, R.unref(2)) == 0x1100)
        #expect(device.scanouts == [Self.scanout(1, width: 64, height: 32), nil])
        #expect(changes.taken().map(\.change) == [.scanout(nil)])
    }

    // One resource across two scanouts, as Xorg's single framebuffer for every monitor has it.
    @Test func flushesReachTheScanoutsTheRectangleMeets() {
        let device = makeDevice()
        send(device, R.create2D(1, width: 256, height: 64))
        send(device, R.create2D(2, width: 64, height: 64))
        send(device, Self.setScanout(0, resource: 1, width: 128, height: 64))
        send(device, Self.setScanout(1, resource: 1, x: 128, width: 128, height: 64))
        _ = changes.taken()
        send(device, Self.flush(1, x: 0, width: 64, height: 64))
        #expect(changes.taken().map(\.scanout) == [0])
        send(device, Self.flush(1, x: 100, width: 64, height: 64))
        #expect(changes.taken().map(\.scanout) == [0, 1])
        send(device, Self.flush(1, x: 200, width: 56, height: 64))
        #expect(changes.taken().map(\.scanout) == [1])
        send(device, Self.flush(2, x: 0, width: 64, height: 64))
        #expect(changes.taken().isEmpty, "a flush of a resource no scanout shows")
        #expect(device.counters.flushes == 3)
        #expect(changes.taken().isEmpty)
    }

    // Each scanout keeps its own cursor, as QEMU does: a command changes the one of the scanout it names (ADR-0226).
    @Test func eachScanoutHasItsOwnCursor() {
        let device = makeDevice()
        send(device, R.create2D(1, width: 64, height: 32))
        send(device, R.create2D(2, format: 1, width: 64, height: 64))
        send(device, Self.setScanout(0, resource: 1, width: 64, height: 32))
        send(device, Self.setScanout(1, resource: 1, width: 64, height: 32))
        _ = changes.taken()
        let update = R.request(R.header(0x0300) + R.words(1, 5, 6, 0, 2, 3, 4, 0))
        #expect(type(device, update, on: .cursor) == 0x1100)
        #expect(device.frame(of: 1).cursor?.resource == 2 && device.frame(of: 0).cursor == nil)
        #expect(changes.taken().map(\.scanout) == [1])
        #expect(type(device, R.request(R.header(0x0301) + R.words(0, 7, 8, 0, 0, 0, 0, 0)), on: .cursor) == 0x1100)
        #expect(device.frame(of: 0).cursor == nil, "scanout 0 has no cursor to move")
        #expect(type(device, R.request(R.header(0x0301) + R.words(1, 7, 8, 0, 0, 0, 0, 0)), on: .cursor) == 0x1100)
        #expect(device.frame(of: 1).cursor?.x == 7)
        let moved = device.cursor(onScanout: 1)
        #expect(moved?.hotX == 3 && moved?.hotY == 4, "a move keeps the hot spot")
        #expect(changes.taken().map(\.scanout) == [1])
        let shown = R.request(R.header(0x0300) + R.words(0, 1, 1, 0, 2, 0, 0, 0))
        #expect(type(device, shown, on: .cursor) == 0x1100)
        let hidden = R.request(R.header(0x0300) + R.words(1, 0, 0, 0, 0, 0, 0, 0))
        #expect(type(device, hidden, on: .cursor) == 0x1100)
        #expect(device.frame(of: 0).cursor?.resource == 2, "hiding scanout 1's keeps scanout 0's")
        _ = changes.taken()
        let past = R.request(R.header(0x0300) + R.words(2, 5, 6, 0, 2, 0, 0, 0))
        #expect(type(device, past, on: .cursor) == 0x1202 && changes.taken().isEmpty)
    }

    // The renderer reads a new shape once, at its own size and without a cursor, for the Mac's pointer to wear; a
    // move reads nothing, and a scanout that shows no cursor has no shape (ADR-0226).
    @Test func eachUpdateReadsItsShapeOnce() {
        let device = makeDevice()
        let shapes = Mutex<[(scanout: Int, hot: [Int]?, size: [Int]?)]>([])
        device.cursorShaped = { scanout, shape in
            shapes.withLock {
                $0.append(
                    (scanout, shape.map { [$0.hotX, $0.hotY] }, shape.map { [$0.pixels.width, $0.pixels.height] }))
            }
        }
        send(device, R.create2D(1, width: 64, height: 32))
        send(device, R.create2D(2, format: 1, width: 64, height: 64))
        send(device, Self.setScanout(1, resource: 1, width: 64, height: 32))
        let reads = renderer.current.reads.count
        #expect(type(device, R.request(R.header(0x0300) + R.words(1, 5, 6, 0, 2, 3, 4, 0)), on: .cursor) == 0x1100)
        #expect(type(device, R.request(R.header(0x0301) + R.words(1, 7, 8, 0, 0, 0, 0, 0)), on: .cursor) == 0x1100)
        let read = renderer.current.reads.dropFirst(reads)
        #expect(read.count == 1, "a move reads nothing")
        #expect(read.first?.frame.scanout?.resource == 2 && read.first?.frame.cursor == nil)
        #expect(read.first.map { [$0.width, $0.height] } == [64, 64])
        #expect(type(device, R.request(R.header(0x0300) + R.words(1, 0, 0, 0, 0, 0, 0, 0)), on: .cursor) == 0x1100)
        let taken = shapes.withLock { $0 }
        #expect(taken.map(\.scanout) == [1, 1])
        #expect(taken.map(\.hot) == [[3, 4], nil] && taken.first?.size == [64, 64])
    }

    @Test func aPresentWithoutTheCursorLeavesItOut() throws {
        let device = makeDevice()
        send(device, R.create2D(1, width: 64, height: 32))
        send(device, R.create2D(2, format: 1, width: 64, height: 64))
        send(device, Self.setScanout(0, resource: 1, width: 64, height: 32))
        #expect(type(device, R.request(R.header(0x0300) + R.words(0, 5, 6, 0, 2, 3, 4, 0)), on: .cursor) == 0x1100)
        let metal = try #require(MTLCreateSystemDefaultDevice())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 64, height: 32, mipmapped: false)
        let texture = try #require(metal.makeTexture(descriptor: descriptor))
        let event = try #require(metal.makeSharedEvent())
        #expect(device.present(into: texture, signal: event, value: 1, cursor: false))
        #expect(device.present(into: texture, signal: event, value: 2))
        #expect(renderer.current.presents.map { $0.frame.cursor?.resource } == [nil, 2])
    }

    // A scanout without a monitor is not enabled; the others go side by side, or where the host places them.
    @Test func displayInfoEnablesTheConnectedPorts() {
        let edid = [UInt8](repeating: 0, count: 128)
        let modes = VirglDevice.modes(of: [
            GPUDisplay(width: 1920, height: 1200, edid: edid),
            GPUDisplay(width: 1280, height: 800, edid: edid, isConnected: false),
            GPUDisplay(width: 1280, height: 800, edid: edid),
            GPUDisplay(width: 1024, height: 768, edid: edid, place: (x: 0, y: 1200)),
        ])
        #expect(modes.map(\.enabled) == [true, false, true, true])
        #expect(modes.map(\.x) == [0, 0, 1920, 0] && modes[3].y == 1200)
    }

    @Test func aResetTurnsEveryScanoutOff() {
        let device = makeDevice()
        send(device, R.create2D(1, width: 64, height: 32))
        send(device, Self.setScanout(1, resource: 1, width: 64, height: 32))
        _ = changes.taken()
        device.reset()
        #expect(device.scanouts == [nil, nil])
        let told = changes.taken()
        #expect(told.map(\.scanout) == [0, 1] && told.allSatisfy { $0.change == .scanout(nil) })
    }

    @Test func readsAndPresentsTheScanoutAsked() throws {
        let device = makeDevice()
        send(device, R.create2D(1, width: 64, height: 32))
        send(device, R.create2D(2, width: 32, height: 32))
        send(device, Self.setScanout(0, resource: 1, width: 64, height: 32))
        send(device, Self.setScanout(1, resource: 2, width: 32, height: 32))
        _ = try #require(device.read(width: 32, height: 32, scanout: 1))
        #expect(renderer.current.reads.last?.frame.scanout?.resource == 2)
        let black = try #require(device.read(width: 4, height: 4, scanout: 2))
        #expect(black.bytes == Data(count: 64) && renderer.current.reads.count == 1, "no scanout there")
    }
}

// The GPU's thread tells each scanout's changes, counts and what it shows without a wait, and takes a request's bytes
// as either engine's transport hands them.
@Suite(.timeLimit(.minutes(1))) struct VirglGPUScanoutTests {
    typealias R = GPURequests

    final class Replies: Sendable {
        let list = Mutex<[Data]>([])
        let arrived = DispatchSemaphore(value: 0)

        func take(_ reply: Data) {
            list.withLock { $0.append(reply) }
            arrived.signal()
        }

        func wait(for count: Int) -> [Data] {
            for _ in 0..<count {
                guard arrived.wait(timeout: .now() + 10) == .success else { break }
            }
            return list.withLock { $0 }
        }
    }

    func started(_ renderer: FakeGPURenderer) throws -> VirglGPU {
        let gpu = VirglGPU(
            displays: [GPUDisplay(width: 1280, height: 800, edid: nil), GPUDisplay(width: 640, height: 480, edid: nil)])
        try gpu.start { renderer }
        return gpu
    }

    func settle(_ gpu: VirglGPU) {
        let done = DispatchSemaphore(value: 0)
        gpu.afterQueuedWork { done.signal() }
        _ = done.wait(timeout: .now() + 10)
    }

    @Test func publishesEachScanoutAndTheCursor() throws {
        let renderer = FakeGPURenderer()
        let gpu = try started(renderer)
        defer { gpu.stop() }
        let told = Mutex<[Int]>([])
        gpu.onDisplayChange { scanout, _ in told.withLock { $0.append(scanout) } }
        let replies = Replies()
        let ram = TestRAM()
        for request in [
            R.header(0x0101) + R.words(1, 2, 64, 32), R.header(0x0101) + R.words(2, 1, 64, 64),
            R.header(0x0103) + R.words(0, 0, 64, 32, 1, 1),
        ] {
            gpu.receive(Data(request), on: .control, map: ram.map, reply: replies.take)
        }
        gpu.receive(
            Data(R.header(0x0300) + R.words(1, 9, 10, 0, 2, 1, 1, 0)), on: .cursor, map: ram.map, reply: replies.take)
        #expect(replies.wait(for: 4).map(R.type) == [0x1100, 0x1100, 0x1100, 0x1100])
        settle(gpu)
        #expect(gpu.shown(onScanout: 1)?.resource == 1 && gpu.shown(onScanout: 0) == nil)
        #expect(gpu.generation(ofScanout: 1) == 2 && gpu.generation(ofScanout: 0) == 0)
        #expect(gpu.cursor(onScanout: 1)?.x == 9 && gpu.cursor(onScanout: 0) == nil)
        #expect(told.withLock { $0 } == [1, 1])
        #expect(gpu.scanout(1).generation == 2 && gpu.scanoutCount == 2)
    }

    // A request shorter than its header claims no fence; one cut short of its structure is a parameter error.
    @Test func receivesWhatATransportCopied() throws {
        let renderer = FakeGPURenderer()
        let gpu = try started(renderer)
        defer { gpu.stop() }
        let replies = Replies()
        let ram = TestRAM()
        gpu.receive(Data(R.header(0x0100, fence: 4).prefix(23)), on: .control, map: ram.map, reply: replies.take)
        gpu.receive(Data(R.header(0x0101) + R.words(1)), on: .control, map: ram.map, reply: replies.take)
        gpu.receive(Data(R.header(0x0101) + R.words(1, 2, 64, 32)), on: .control, map: ram.map, reply: replies.take)
        let entries = [(TestRAM.base, UInt32(4096)), (TestRAM.base + 8192, UInt32(8192))]
        let attach = R.header(0x0106) + R.words(1, 2) + entries.flatMap { R.bytes($0.0) + R.words($0.1, 0) }
        gpu.receive(Data(attach), on: .control, map: ram.map, reply: replies.take)
        let delivered = replies.wait(for: 4)
        #expect(delivered.map(R.type) == [0x1200, 0x1205, 0x1100, 0x1100])
        #expect(delivered.first.flatMap(R.fence) == nil)
        #expect(renderer.current.backings[1] == [4096, 8192], "the backing reached the renderer as guest memory")
    }
}
