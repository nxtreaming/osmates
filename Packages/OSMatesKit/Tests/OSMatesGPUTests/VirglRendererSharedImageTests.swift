import Foundation
import OSMatesTesting
import OSMatesVirgl
import Testing

@testable import OSMatesGPU

// A Windows 3D driver's Direct3D driver makes primaries and shared surfaces as virgl textures, asks their layout, and
// imports them into Venus with that linear layout. With shared images the texture lies in shared memory that vrend
// draws as a Metal texture and Venus imports as host memory, so neither copies (ADR-0193 point 11).
extension VirglRendererTests {
    // The layout of virgl's 80-byte reply: modifier, plane count, then each plane's offset, stride and size.
    struct ResourceLayout: Equatable {
        var modifier: UInt64
        var planes: UInt32
        var offset: UInt64
        var stride: UInt32
        var size: UInt32

        init(_ bytes: UnsafeRawPointer) {
            modifier = bytes.loadUnaligned(as: UInt64.self)
            planes = bytes.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
            offset = bytes.loadUnaligned(fromByteOffset: 16, as: UInt64.self)
            stride = bytes.loadUnaligned(fromByteOffset: 24, as: UInt32.self)
            size = bytes.loadUnaligned(fromByteOffset: 28, as: UInt32.self)
        }
    }

    static let primaryBind: UInt32 = 1 << 1 | 1 << 3 | 1 << 7 | 1 << 18 | 1 << 20
    // Room for every device extension's 268 bytes in a reply.
    static let replySize: UInt64 = 1 << 17

    // The device extensions Venus offers the guest: their count, then that many names.
    static func deviceExtensions(
        of physicalDevice: UInt64, reply: UnsafeRawPointer, venus: ([UInt32]) throws -> Bool
    ) throws -> Set<String> {
        typealias V = VenusCommands
        guard try venus(V.deviceExtensions(of: physicalDevice, count: 0)) else { return [] }
        let count = Int(reply.loadUnaligned(fromByteOffset: 16, as: UInt32.self))
        guard try venus(V.deviceExtensions(of: physicalDevice, count: UInt32(count))) else { return [] }
        return Set(
            (0..<count).map { index in
                let name = UnsafeRawBufferPointer(start: reply + 36 + 268 * index, count: 256)
                return String(decoding: name.prefix { $0 != 0 }, as: UTF8.self)
            })
    }

    @Test(.enabled(if: VenusBundle.server != nil)) func sharesAPrimaryWithVenusInSharedMemory() async throws {
        typealias V = VenusCommands
        let folder = try #require(ANGLELibraries.folder)
        let server = try #require(VenusBundle.server)
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil, hostVisible: true)
        try gpu.start { try VirglRenderer(libraries: folder, renderServer: server, sharesImages: true) }
        defer { gpu.stop() }
        gpu.driverReady(features: .offered)
        let region = FakeGPUSharedMemory(size: 1 << 22)
        region.update { $0.answersAtOnce = true }
        gpu.attach(sharedMemory: region)
        let ram = TestRAM()

        func answer(_ request: GPURequest) throws -> UInt32 {
            R.type(of: try send(gpu, request, ram: ram))
        }
        func mapped(_ resource: UInt32, at offset: UInt64) throws -> UnsafeMutableRawPointer? {
            guard try answer(R.mapBlob(resource, at: offset)) == 0x1106 else { return nil }
            return region.current.mapped[offset].flatMap { UnsafeMutableRawPointer(bitPattern: $0.address) }
        }

        // Venus in context 1 with the extensions the guest's driver enables for its Direct3D driver; the host has
        // neither external memory one.
        #expect(try answer(R.contextCreate(1, name: "venus", contextInit: 4)) == 0x1100)
        #expect(try answer(R.createBlob(101, flags: 1, blob: 0, size: Self.replySize, context: 1)) == 0x1100)
        let reply = try #require(try mapped(101, at: 0))
        var fence: UInt64 = 1 << 44
        func venus(_ command: [UInt32]) throws -> Bool {
            reply.initializeMemory(as: UInt8.self, repeating: 0, count: 64)
            fence += 1
            let done = try send(gpu, R.submit(1, V.seekReply() + command, fence: fence, ring: 0), ram: ram)
            return R.type(of: done) == 0x1100 && reply.loadUnaligned(as: UInt32.self) == command[0]
                && reply.loadUnaligned(fromByteOffset: 4, as: Int32.self) == 0
        }
        func run(_ commands: [UInt32]) throws -> Bool {
            fence += 1
            return try answer(R.submit(1, commands, fence: fence, ring: 0)) == 0x1100
        }
        fence += 1
        #expect(try answer(R.submit(1, V.replyStream(101, size: Self.replySize), fence: fence, ring: 0)) == 0x1100)
        #expect(try venus(V.instance(1)))
        #expect(try venus(V.physicalDevices(instance: 1, ids: [2])))
        let offered = try Self.deviceExtensions(of: 2, reply: reply, venus: venus)
        #expect(
            offered.isSuperset(of: ["VK_EXT_external_memory_dma_buf", "VK_EXT_image_drm_format_modifier"]),
            "\(offered.sorted())")
        let extensions = [
            "VK_EXT_image_drm_format_modifier", "VK_EXT_external_memory_dma_buf", "VK_KHR_external_memory_fd",
        ]
        #expect(try venus(V.device(3, physicalDevice: 2, extensions: extensions)))

        // The kernel driver's virgl context makes a 60 by 32 B8G8R8A8 primary and asks its layout into a buffer.
        let (width, height) = (60, 32)
        #expect(try answer(R.contextCreate(2, name: "kernel", contextInit: 2)) == 0x1100)
        let primary = R.create3D(8, bind: Self.primaryBind, width: UInt32(width), height: UInt32(height))
        #expect(try answer(primary) == 0x1100)
        #expect(try answer(R.attach(8, [(TestRAM.base, UInt32(width * height * 4))])) == 0x1100)
        let query = R.create3D(9, target: 0, format: 64, bind: 1 << 17, width: 4096, height: 1)
        #expect(try answer(query) == 0x1100)
        #expect(try answer(R.attach(9, [(TestRAM.base + 0x4_0000, 4096)])) == 0x1100)
        for resource: UInt32 in [8, 9] {
            #expect(try answer(R.request(R.header(0x0202, context: 2) + R.words(resource, 0))) == 0x1100)
        }
        #expect(try answer(R.submit(2, [63 | 2 << 16, 9, 8])) == 0x1100)
        let layout = ResourceLayout(UnsafeRawPointer(ram.bytes + 0x4_0000))
        #expect(layout.modifier == 0 && layout.planes == 1 && layout.offset == 0, "\(layout)")
        #expect(layout.stride == 256 && layout.size == 256 * UInt32(height), "rows of 256 bytes: \(layout)")

        // Venus imports the primary as the guest's driver does: its memory, then an image of the linear modifier at
        // that layout bound to it, as dma-buf memory, which here is the texture's shared memory.
        #expect(try answer(R.request(R.header(0x0202, context: 1) + R.words(8, 0))) == 0x1100)
        #expect(try venus(V.resourceProperties(device: 3, resource: 8)))
        let bytes = UInt64(layout.stride) * UInt64(height)
        #expect(
            try venus(
                V.linearModifierImage(
                    40, device: 3, width: UInt32(width), height: UInt32(height),
                    stride: UInt64(layout.stride))))
        #expect(try venus(V.allocate(10, device: 3, size: bytes, type: 0, importing: 8)))
        #expect(try venus(V.bind(image: 40, memory: 10, device: 3)))

        // Venus' GPU writes each row through a buffer on the same memory, as Direct3D would render into the image.
        func color(_ y: Int) -> UInt32 { 0xFF00_0000 | UInt32(y) << 8 | 0x40 }
        #expect(try run(V.queue(30, device: 3)))
        #expect(try venus(V.buffer(31, device: 3, size: bytes)))
        #expect(try venus(V.bind(buffer: 31, memory: 10, device: 3)))
        #expect(try venus(V.commandPool(32, device: 3)))
        #expect(try venus(V.commandBuffer(33, pool: 32, device: 3)))
        #expect(try venus(V.begin(33)))
        for y in 0..<height {
            let row = UInt64(y) * UInt64(layout.stride)
            #expect(try run(V.fill(33, buffer: 31, offset: row, size: UInt64(width * 4), with: color(y))))
        }
        #expect(try venus(V.end(33)))
        #expect(try venus(V.fence(34, device: 3)))
        #expect(try venus(V.submit(33, queue: 30, fence: 34)))
        #expect(try venus(V.wait(for: 34, device: 3, nanoseconds: 5_000_000_000)))

        // vrend reads the texture, whose rows are Venus' writes, and the display shows them.
        let box = [0, 0, 0, UInt32(width), UInt32(height), 1]
        #expect(try answer(R.transfer3D(8, box: box, stride: UInt32(width * 4), toHost: false)) == 0x1100)
        let wrong = (0..<width * height).filter { index in
            ram.bytes.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self) != color(index / width)
        }
        #expect(wrong.isEmpty, "\(wrong.count) pixels differ, the first at \(wrong.first ?? 0)")
        let scanout: [GPURequest] = [
            R.request(R.header(0x0103) + R.words(0, 0, UInt32(width), UInt32(height), 0, 8)),
            R.request(R.header(0x0104) + R.words(0, 0, UInt32(width), UInt32(height), 8, 0)),
        ]
        for request in scanout {
            #expect(try answer(request) == 0x1100)
        }
        let shown = [UInt8](try #require(await gpu.read(width: width, height: height)).bytes)
        for (x, y) in [(0, 0), (59, 0), (0, 31), (59, 31), (17, 13)] {
            let at = (y * width + x) * 4
            #expect(Array(shown[at..<at + 3]) == [0x40, UInt8(y), 0], "(\(x), \(y))")
        }

        #expect(gpu.counters.lostContexts == 0, "\(gpu.counters)")
        #expect(region.current.violations.isEmpty)
    }

    // Without shared images Venus offers the guest neither extension, though KosmicKrisp has the modifier, and vrend
    // refuses to type Venus memory, which ends the context that asked: the signed driver and Linux guests see Venus and
    // vrend as before (ADR-0193 point 11).
    @Test(.enabled(if: VenusBundle.server != nil)) func keepsVenusAndVrendAsTheyWereWithoutSharedImages() throws {
        typealias V = VenusCommands
        let folder = try #require(ANGLELibraries.folder)
        let server = try #require(VenusBundle.server)
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil, hostVisible: true)
        try gpu.start { try VirglRenderer(libraries: folder, renderServer: server) }
        defer { gpu.stop() }
        gpu.driverReady(features: .offered)
        let region = FakeGPUSharedMemory(size: 1 << 22)
        region.update { $0.answersAtOnce = true }
        gpu.attach(sharedMemory: region)
        let ram = TestRAM()

        func answer(_ request: GPURequest) throws -> UInt32 {
            R.type(of: try send(gpu, request, ram: ram))
        }
        #expect(try answer(R.contextCreate(1, name: "venus", contextInit: 4)) == 0x1100)
        #expect(try answer(R.createBlob(101, flags: 1, blob: 0, size: Self.replySize, context: 1)) == 0x1100)
        #expect(try answer(R.mapBlob(101, at: 0)) == 0x1106)
        let reply = try #require(region.current.mapped[0].flatMap { UnsafeMutableRawPointer(bitPattern: $0.address) })
        var fence: UInt64 = 1 << 45
        func venus(_ command: [UInt32]) throws -> Bool {
            reply.initializeMemory(as: UInt8.self, repeating: 0, count: 64)
            fence += 1
            let done = try send(gpu, R.submit(1, V.seekReply() + command, fence: fence, ring: 0), ram: ram)
            return R.type(of: done) == 0x1100 && reply.loadUnaligned(as: UInt32.self) == command[0]
                && reply.loadUnaligned(fromByteOffset: 4, as: Int32.self) == 0
        }
        fence += 1
        #expect(try answer(R.submit(1, V.replyStream(101, size: Self.replySize), fence: fence, ring: 0)) == 0x1100)
        #expect(try venus(V.instance(1)))
        #expect(try venus(V.physicalDevices(instance: 1, ids: [2])))
        let offered = try Self.deviceExtensions(of: 2, reply: reply, venus: venus)
        #expect(offered.contains("VK_KHR_external_memory_fd"), "\(offered.sorted())")
        #expect(
            offered.isDisjoint(with: ["VK_EXT_external_memory_dma_buf", "VK_EXT_image_drm_format_modifier"]),
            "\(offered.sorted())")
        #expect(try venus(V.device(3, physicalDevice: 2)))

        // A kernel driver's VIRGL context gives Venus memory a format and a layout, as its presents would.
        #expect(try venus(V.allocate(20, device: 3, size: 65536, type: 0, exporting: V.noHandleType)))
        #expect(try answer(R.createBlob(200, flags: 3, blob: 20, size: 65536, context: 1)) == 0x1100)
        #expect(try answer(R.contextCreate(2, name: "present", contextInit: 2)) == 0x1100)
        #expect(try answer(R.request(R.header(0x0202, context: 2) + R.words(200, 0))) == 0x1100)
        let bind: UInt32 = 1 << 1 | 1 << 3 | 1 << 18 | 1 << 20
        #expect(try answer(R.submit(2, [49 | 10 << 16, 200, 1, bind, 64, 32, 0, 0, 0, 512, 4096])) == 0x1205)
        #expect(gpu.counters.lostContexts == 1, "\(gpu.counters)")
        #expect(region.current.violations.isEmpty)
    }

    // Without shared images a texture keeps vrend's own storage, and a layout query is refused as before, which ends
    // the context that asked.
    @Test func refusesTheLayoutQueryWithoutSharedImages() throws {
        let folder = try #require(ANGLELibraries.folder)
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil)
        try gpu.start { try VirglRenderer(libraries: folder) }
        defer { gpu.stop() }
        gpu.driverReady(features: .offered)
        let ram = TestRAM()
        func answer(_ request: GPURequest) throws -> UInt32 {
            R.type(of: try send(gpu, request, ram: ram))
        }

        #expect(try answer(R.contextCreate(2, name: "kernel", contextInit: 2)) == 0x1100)
        #expect(try answer(R.create3D(8, bind: Self.primaryBind, width: 60, height: 32)) == 0x1100)
        #expect(try answer(R.create3D(9, target: 0, format: 64, bind: 1 << 17, width: 4096, height: 1)) == 0x1100)
        #expect(try answer(R.attach(9, [(TestRAM.base + 0x4_0000, 4096)])) == 0x1100)
        for resource: UInt32 in [8, 9] {
            #expect(try answer(R.request(R.header(0x0202, context: 2) + R.words(resource, 0))) == 0x1100)
        }
        #expect(try answer(R.submit(2, [63 | 2 << 16, 9, 8])) == 0x1205)
        #expect(gpu.counters.lostContexts == 1, "\(gpu.counters)")
    }
}

extension VenusCommands {
    static let enumerateDeviceExtensionProperties: UInt32 = 14

    // No layer; `count` names to fill, or none to ask for the count. The reply has the count at byte 16 and each
    // name, 256 bytes, at byte 36 + 268 * its index.
    static func deviceExtensions(of physicalDevice: UInt64, count: UInt32) -> [UInt32] {
        header(enumerateDeviceExtensionProperties) + u64(physicalDevice) + u64(0) + u64(1) + [count]
            + u64(UInt64(count))
    }

    // Its extensions by name, each a counted string padded to 4 bytes.
    static func device(_ id: UInt64, physicalDevice: UInt64, extensions: [String]) -> [UInt32] {
        let queue: [UInt32] = [2] + u64(0) + [0, 0, 1] + u64(1) + [Float(1).bitPattern]
        let names = extensions.flatMap { name -> [UInt32] in
            var bytes = Array(name.utf8) + [0]
            let size = UInt64(bytes.count)
            bytes += [UInt8](repeating: 0, count: (4 - bytes.count % 4) % 4)
            let words = stride(from: 0, to: bytes.count, by: 4).map { at in
                UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]) << 16
                    | UInt32(bytes[at + 3]) << 24
            }
            return u64(size) + words
        }
        return header(createDevice) + u64(physicalDevice) + u64(1) + [3] + u64(0) + [0, 1] + u64(1) + queue + [0]
            + u64(0) + [UInt32(extensions.count)] + u64(UInt64(extensions.count)) + names + u64(0) + u64(0) + u64(1)
            + u64(id)
    }

    // B8G8R8A8 of the linear DRM format modifier at `stride`, for dma-buf memory, as the Direct3D driver opens a
    // primary.
    static func linearModifierImage(_ id: UInt64, device: UInt64, width: UInt32, height: UInt32, stride: UInt64)
        -> [UInt32]
    {
        let plane = u64(0) + u64(0) + u64(stride) + u64(0) + u64(0)
        let modifier: [UInt32] = u64(1) + [1_000_158_004] + u64(0) + u64(0) + [1] + u64(1) + plane
        let external: [UInt32] = u64(1) + [1_000_072_001] + modifier + [0x200]
        let fields: [UInt32] = [0, 1, 44, width, height, 1, 1, 1, 1, 1_000_158_000, 0x17, 0, 0] + u64(0) + [0]
        return header(createImage) + u64(device) + u64(1) + [14] + external + fields + u64(0) + u64(1) + u64(id)
    }

    static func fill(_ commandBuffer: UInt64, buffer: UInt64, offset: UInt64, size: UInt64, with word: UInt32)
        -> [UInt32]
    {
        header(fillBuffer, reply: false) + u64(commandBuffer) + u64(buffer) + u64(offset) + u64(size) + [word]
    }
}
