import Foundation
import OSMatesTesting
import OSMatesVirgl
import Testing

@testable import OSMatesGPU

// Venus memory one context shares and another imports as host memory, as a Windows guest's Direct3D processes share
// surfaces (ADR-0166). In the renderer's serialized suite, as one renderer lives in a process at a time.
extension VirglRendererTests {
    @Test(.enabled(if: VenusBundle.server != nil)) func importsVenusMemoryAnotherContextShares() throws {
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

        func ok(_ request: GPURequest) throws -> Bool {
            R.type(of: try send(gpu, request, ram: ram)) == 0x1100
        }
        func mapped(_ resource: UInt32, at offset: UInt64) throws -> Data {
            try send(gpu, R.mapBlob(resource, at: offset), ram: ram)
        }

        // Each context's reply stream is a blob the test reads where the region maps it.
        var replies: [UInt32: UnsafeMutableRawPointer] = [:]
        var fence: UInt64 = 1 << 42
        func call(_ context: UInt32, _ command: [UInt32]) throws -> (type: UInt32, result: Int32)? {
            let reply = try #require(replies[context])
            reply.initializeMemory(as: UInt8.self, repeating: 0, count: 64)
            fence += 1
            let done = try send(gpu, R.submit(context, V.seekReply() + command, fence: fence, ring: 0), ram: ram)
            guard R.type(of: done) == 0x1100, R.fence(of: done) == fence else { return nil }
            return (reply.loadUnaligned(as: UInt32.self), reply.loadUnaligned(fromByteOffset: 4, as: Int32.self))
        }
        func succeeds(_ context: UInt32, _ command: [UInt32]) throws -> Bool {
            try call(context, command).map { $0.type == command[0] && $0.result == 0 } ?? false
        }
        // A reply stream is Venus' own map, not shareable memory: its properties are refused, yet the context answers.
        func answers(_ context: UInt32, resourceOnlyMapped resource: UInt32) throws -> Bool {
            try call(context, V.resourceProperties(device: 3, resource: resource)).map {
                $0.type == V.memoryResourceProperties && $0.result == V.invalidExternalHandle
            } ?? false
        }
        // Commands without a reply, done once their fence on ring 0 is.
        func run(_ context: UInt32, _ commands: [UInt32]) throws -> Bool {
            fence += 1
            return try ok(R.submit(context, commands, fence: fence, ring: 0))
        }

        for context: UInt32 in [1, 2] {
            let stream = 100 + context
            let offset = UInt64(context - 1) * 16384
            #expect(try ok(R.contextCreate(context, name: "venus-\(context)", contextInit: 4)))
            #expect(try ok(R.createBlob(stream, flags: 1, blob: 0, size: 16384, context: context)))
            #expect(R.type(of: try mapped(stream, at: offset)) == 0x1106)
            let address = try #require(region.current.mapped[offset]?.address)
            replies[context] = UnsafeMutableRawPointer(bitPattern: address)
            #expect(try run(context, V.replyStream(stream, size: 16384)))
            #expect(try succeeds(context, V.instance(1)))
            #expect(try succeeds(context, V.physicalDevices(instance: 1, ids: [2])))
            #expect(try succeeds(context, V.device(3, physicalDevice: 2)))
        }

        // A shared memory blob as the kernel driver makes its surfaces; KosmicKrisp's one type is the spoofed 0 and 1.
        #expect(try ok(R.createBlob(200, flags: 1, blob: 0, size: 65536, context: 1)))
        #expect(try ok(R.request(R.header(0x0202, context: 2) + R.words(200, 0))))
        let properties = try #require(try call(2, V.resourceProperties(device: 3, resource: 200)))
        #expect(properties.type == V.memoryResourceProperties && properties.result == 0)
        let reply = try #require(replies[2])
        #expect(reply.loadUnaligned(fromByteOffset: 40, as: UInt64.self) == 65536, "the allocation size")
        #expect(reply.loadUnaligned(fromByteOffset: 48, as: UInt32.self) == 0b11, "the memory types")
        #expect(try succeeds(2, V.allocate(10, device: 3, size: 60000, type: 0, importing: 200)), "rounded to a page")
        let past = try call(2, V.allocate(11, device: 3, size: 65537, type: 0, importing: 200))
        #expect(past?.result == V.invalidExternalHandle, "past the resource")
        #expect(try ok(R.request(R.header(0x0203, context: 2) + R.words(200, 0))))

        // After the detach, context 2's GPU fills a buffer on the imported memory, and the words reach the blob's own
        // map, where the kernel driver reads its surface.
        #expect(try run(2, V.queue(30, device: 3)))
        #expect(try succeeds(2, V.buffer(31, device: 3, size: 4096)))
        #expect(try succeeds(2, V.bind(buffer: 31, memory: 10, device: 3)))
        #expect(try succeeds(2, V.commandPool(32, device: 3)))
        #expect(try succeeds(2, V.commandBuffer(33, pool: 32, device: 3)))
        #expect(try succeeds(2, V.begin(33)))
        #expect(try run(2, V.fill(33, buffer: 31, size: 4096, with: 0x5EED_F00D)))
        #expect(try succeeds(2, V.end(33)))
        #expect(try succeeds(2, V.fence(34, device: 3)))
        #expect(try succeeds(2, V.submit(33, queue: 30, fence: 34)))
        #expect(try succeeds(2, V.wait(for: 34, device: 3, nanoseconds: 5_000_000_000)))
        #expect(R.type(of: try mapped(200, at: 1 << 21)) == 0x1106)
        let surface = try #require(region.current.mapped[1 << 21].flatMap { UnsafeRawPointer(bitPattern: $0.address) })
        let words = (0..<1025).map { surface.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self) }
        #expect(words.dropLast().allSatisfy { $0 == 0x5EED_F00D }, "\(words.prefix(4))")
        #expect(words.last == 0, "past the buffer")
        #expect(try run(2, V.destroy(buffer: 31, device: 3) + V.free(10, device: 3)), "freed after the detach")
        #expect(try answers(2, resourceOnlyMapped: 102), "context 2 goes on")

        let first = try #require(replies[1])
        #expect(try succeeds(1, V.swapchainImage(40, device: 3, width: 800, height: 600)))
        #expect(try call(1, V.requirements(of: 40, device: 3))?.type == V.getImageMemoryRequirements)
        let size = first.loadUnaligned(fromByteOffset: 12, as: UInt64.self)
        let types = first.loadUnaligned(fromByteOffset: 28, as: UInt32.self)
        #expect(size >= 800 * 600 * 4 && types & 1 != 0, "size \(size), memory types \(types)")
        // No handle type: the guest's Venus replaces the ones asked for with the renderer's, and this host has none.
        let memory = V.allocate(41, device: 3, size: size, type: 0, exporting: V.noHandleType, dedicatedTo: 40)
        #expect(try succeeds(1, memory))
        #expect(try succeeds(1, V.bind(image: 40, memory: 41, device: 3)))
        // The guest's kernel driver rounds a blob up to 16 KiB.
        let pages = (size + 16383) / 16384 * 16384
        #expect(try ok(R.createBlob(204, flags: 2, blob: 41, size: pages, context: 1)), "the buffer's blob")
        #expect(try ok(R.request(R.header(0x0202, context: 2) + R.words(204, 0))))
        #expect(try succeeds(2, V.resourceProperties(device: 3, resource: 204)))
        #expect(try succeeds(2, V.swapchainImage(43, device: 3, width: 800, height: 600)))
        #expect(try succeeds(2, V.allocate(42, device: 3, size: size, type: 0, importing: 204, dedicatedTo: 43)))
        #expect(try succeeds(2, V.bind(image: 43, memory: 42, device: 3)))

        #expect(try succeeds(1, V.allocate(20, device: 3, size: 65536, type: 0, exporting: V.noHandleType)))
        #expect(try ok(R.createBlob(201, flags: 2, blob: 20, size: 65536, context: 1)))
        #expect(try ok(R.request(R.header(0x0202, context: 2) + R.words(201, 0))))
        #expect(try succeeds(2, V.resourceProperties(device: 3, resource: 201)))
        #expect(try succeeds(2, V.allocate(12, device: 3, size: 65536, type: 0, importing: 201)))

        // The driver's own type is host visible and cached, so such a blob maps as cached memory.
        #expect(try succeeds(1, V.allocate(21, device: 3, size: 16384, type: 0, exporting: V.opaqueFD)))
        #expect(try ok(R.createBlob(202, flags: 3, blob: 21, size: 16384, context: 1)))
        let map = try mapped(202, at: 1 << 20)
        #expect(R.type(of: map) == 0x1106 && map[24] == 1, "\([UInt8](map))")

        // A blob larger than its memory is refused.
        #expect(try succeeds(1, V.allocate(22, device: 3, size: 16384, type: 0, exporting: V.opaqueFD)))
        let larger = R.createBlob(203, flags: 2, blob: 22, size: 32768, context: 1)
        #expect(R.type(of: try send(gpu, larger, ram: ram)) != 0x1100)
        #expect(try answers(1, resourceOnlyMapped: 101), "context 1 goes on")

        #expect(gpu.counters.lostContexts == 0, "\(gpu.counters)")
        #expect(region.current.violations.isEmpty)
    }
}

// Venus commands as Mesa's driver encodes them (venus-protocol 1.1.3): a pointer is 0 or 1 before its target, an array
// its count before its items, a struct's pNext chain comes before its fields, and handles and sizes take 8 bytes.
enum VenusCommands {
    static let createInstance: UInt32 = 0
    static let enumeratePhysicalDevices: UInt32 = 2
    static let createDevice: UInt32 = 11
    static let queueSubmit: UInt32 = 18
    static let allocateMemory: UInt32 = 21
    static let freeMemory: UInt32 = 22
    static let bindBufferMemory: UInt32 = 28
    static let bindImageMemory: UInt32 = 29
    static let getImageMemoryRequirements: UInt32 = 31
    static let createFence: UInt32 = 35
    static let waitForFences: UInt32 = 39
    static let createBuffer: UInt32 = 50
    static let destroyBuffer: UInt32 = 51
    static let createImage: UInt32 = 54
    static let createCommandPool: UInt32 = 85
    static let allocateCommandBuffers: UInt32 = 88
    static let beginCommandBuffer: UInt32 = 90
    static let endCommandBuffer: UInt32 = 91
    static let fillBuffer: UInt32 = 118
    static let getDeviceQueue2: UInt32 = 155
    static let setReplyCommandStream: UInt32 = 178
    static let seekReplyCommandStream: UInt32 = 179
    static let memoryResourceProperties: UInt32 = 192
    static let invalidExternalHandle: Int32 = -1_000_072_003
    static let noHandleType: UInt32 = 0
    static let opaqueFD: UInt32 = 1

    static func u64(_ value: UInt64) -> [UInt32] {
        [UInt32(truncatingIfNeeded: value), UInt32(value >> 32)]
    }

    static func header(_ command: UInt32, reply: Bool = true) -> [UInt32] {
        [command, reply ? 1 : 0]
    }

    static func replyStream(_ resource: UInt32, size: UInt64) -> [UInt32] {
        header(setReplyCommandStream, reply: false) + u64(1) + [resource] + u64(0) + u64(size)
    }

    static func seekReply() -> [UInt32] {
        header(seekReplyCommandStream, reply: false) + u64(0)
    }

    // No application info, layers or extensions.
    static func instance(_ id: UInt64) -> [UInt32] {
        header(createInstance) + u64(1) + [1] + u64(0) + [0] + u64(0) + [0] + u64(0) + [0] + u64(0) + u64(0) + u64(1)
            + u64(id)
    }

    static func physicalDevices(instance: UInt64, ids: [UInt64]) -> [UInt32] {
        header(enumeratePhysicalDevices) + u64(instance) + u64(1) + [UInt32(ids.count)] + u64(UInt64(ids.count))
            + ids.flatMap(u64)
    }

    // One queue of family 0; no layers, extensions or features.
    static func device(_ id: UInt64, physicalDevice: UInt64) -> [UInt32] {
        let queue: [UInt32] = [2] + u64(0) + [0, 0, 1] + u64(1) + [Float(1).bitPattern]
        return header(createDevice) + u64(physicalDevice) + u64(1) + [3] + u64(0) + [0, 1] + u64(1) + queue + [0]
            + u64(0) + [0] + u64(0) + u64(0) + u64(0) + u64(1) + u64(id)
    }

    // Its reply has the allocation size of the chained struct at byte 40 and the memory type bits at byte 48.
    static func resourceProperties(device: UInt64, resource: UInt32) -> [UInt32] {
        header(memoryResourceProperties) + u64(device) + [resource] + u64(1) + [1_000_384_001] + u64(1)
            + [1_000_384_003] + u64(0)
    }

    static func allocate(
        _ id: UInt64, device: UInt64, size: UInt64, type: UInt32, importing resource: UInt32? = nil,
        exporting handleTypes: UInt32? = nil, dedicatedTo image: UInt64? = nil
    ) -> [UInt32] {
        var chain = u64(0)
        if let resource {
            chain = u64(1) + [1_000_384_002] + chain + [resource]
        } else if let handleTypes {
            chain = u64(1) + [1_000_072_002] + chain + [handleTypes]
        }
        if let image {
            chain = u64(1) + [1_000_127_001] + chain + u64(image) + u64(0)
        }
        return header(allocateMemory) + u64(device) + u64(1) + [5] + chain + u64(size) + [type] + u64(0) + u64(1)
            + u64(id)
    }

    static func swapchainImage(_ id: UInt64, device: UInt64, width: UInt32, height: UInt32) -> [UInt32] {
        let formats: [UInt32] = u64(1) + [1_000_147_000] + u64(0) + [2] + u64(2) + [44, 50]
        let external: [UInt32] = u64(1) + [1_000_072_001] + formats + [noHandleType]
        let fields: [UInt32] = [8, 1, 44, width, height, 1, 1, 1, 1, 1, 0x17, 0, 0] + u64(0) + [0]
        return header(createImage) + u64(device) + u64(1) + [14] + external + fields + u64(0) + u64(1) + u64(id)
    }

    // Its reply has the size at byte 12, the alignment at byte 20 and the memory type bits at byte 28.
    static func requirements(of image: UInt64, device: UInt64) -> [UInt32] {
        header(getImageMemoryRequirements) + u64(device) + u64(image) + u64(1)
    }

    static func bind(image: UInt64, memory: UInt64, device: UInt64) -> [UInt32] {
        header(bindImageMemory) + u64(device) + u64(image) + u64(memory) + u64(0)
    }

    static func free(_ memory: UInt64, device: UInt64) -> [UInt32] {
        header(freeMemory, reply: false) + u64(device) + u64(memory) + u64(0)
    }

    // Queue 0 of family 0, on ring 1 of the context's timelines; vkr takes each queue once, and only this way.
    static func queue(_ id: UInt64, device: UInt64) -> [UInt32] {
        let timeline: [UInt32] = u64(1) + [1_000_384_005] + u64(0) + [1]
        return header(getDeviceQueue2, reply: false) + u64(device) + u64(1) + [1_000_145_003] + timeline + [0, 0, 0]
            + u64(1) + u64(id)
    }

    // A transfer destination of one queue family.
    static func buffer(_ id: UInt64, device: UInt64, size: UInt64) -> [UInt32] {
        header(createBuffer) + u64(device) + u64(1) + [12] + u64(0) + [0] + u64(size) + [2, 0, 0] + u64(0) + u64(0)
            + u64(1) + u64(id)
    }

    static func bind(buffer: UInt64, memory: UInt64, device: UInt64) -> [UInt32] {
        header(bindBufferMemory) + u64(device) + u64(buffer) + u64(memory) + u64(0)
    }

    static func destroy(buffer: UInt64, device: UInt64) -> [UInt32] {
        header(destroyBuffer, reply: false) + u64(device) + u64(buffer) + u64(0)
    }

    static func commandPool(_ id: UInt64, device: UInt64) -> [UInt32] {
        header(createCommandPool) + u64(device) + u64(1) + [39] + u64(0) + [0, 0] + u64(0) + u64(1) + u64(id)
    }

    // One primary command buffer.
    static func commandBuffer(_ id: UInt64, pool: UInt64, device: UInt64) -> [UInt32] {
        header(allocateCommandBuffers) + u64(device) + u64(1) + [40] + u64(0) + u64(pool) + [0, 1] + u64(1) + u64(id)
    }

    // For one submit.
    static func begin(_ commandBuffer: UInt64) -> [UInt32] {
        header(beginCommandBuffer) + u64(commandBuffer) + u64(1) + [42] + u64(0) + [1] + u64(0)
    }

    static func fill(_ commandBuffer: UInt64, buffer: UInt64, size: UInt64, with word: UInt32) -> [UInt32] {
        header(fillBuffer, reply: false) + u64(commandBuffer) + u64(buffer) + u64(0) + u64(size) + [word]
    }

    static func end(_ commandBuffer: UInt64) -> [UInt32] {
        header(endCommandBuffer) + u64(commandBuffer)
    }

    static func fence(_ id: UInt64, device: UInt64) -> [UInt32] {
        header(createFence) + u64(device) + u64(1) + [8] + u64(0) + [0] + u64(0) + u64(1) + u64(id)
    }

    // One command buffer, no semaphores.
    static func submit(_ commandBuffer: UInt64, queue: UInt64, fence: UInt64) -> [UInt32] {
        let info: [UInt32] = [4] + u64(0) + [0] + u64(0) + u64(0) + [1] + u64(1) + u64(commandBuffer) + [0] + u64(0)
        return header(queueSubmit) + u64(queue) + [1] + u64(1) + info + u64(fence)
    }

    // vkr waits in the context's process, which a test may let it do for a short while.
    static func wait(for fence: UInt64, device: UInt64, nanoseconds: UInt64) -> [UInt32] {
        header(waitForFences) + u64(device) + [1] + u64(1) + u64(fence) + [1] + u64(nanoseconds)
    }
}
