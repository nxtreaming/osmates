import Foundation
import Metal
import OSMatesTesting
import OSMatesVirgl
import Testing

@testable import OSMatesGPU

// A Windows 3D driver scans out host memory its context made, as a Venus driver does here: the renderer shows the
// blob where it lies, so a present reads what the guest drew last with nothing copied at the set or a flush.
extension VirglRendererTests {
    @Test(.enabled(if: VenusBundle.server != nil)) func presentsAHostBlobScanoutFromItsOwnMemory() async throws {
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
        #expect(try answer(R.contextCreate(1, name: "venus", contextInit: 4)) == 0x1100)
        #expect(try answer(R.createBlob(101, flags: 1, blob: 0, size: 16384, context: 1)) == 0x1100)
        let reply = try #require(try mapped(101, at: 0))
        var fence: UInt64 = 1 << 43
        func venus(_ command: [UInt32]) throws -> Bool {
            reply.initializeMemory(as: UInt8.self, repeating: 0, count: 64)
            fence += 1
            let done = try send(gpu, R.submit(1, V.seekReply() + command, fence: fence, ring: 0), ram: ram)
            return R.type(of: done) == 0x1100 && reply.loadUnaligned(as: UInt32.self) == command[0]
                && reply.loadUnaligned(fromByteOffset: 4, as: Int32.self) == 0
        }
        fence += 1
        #expect(try answer(R.submit(1, V.replyStream(101, size: 16384), fence: fence, ring: 0)) == 0x1100)
        #expect(try venus(V.instance(1)))
        #expect(try venus(V.physicalDevices(instance: 1, ids: [2])))
        #expect(try venus(V.device(3, physicalDevice: 2)))

        // A 64 by 32 B8G8R8A8 frame with rows 512 bytes apart from 4 KiB on, as a primary's blob.
        let (width, height, stride, offset, size) = (64, 32, 512, 4096, 65536)
        #expect(try venus(V.allocate(20, device: 3, size: UInt64(size), type: 0, exporting: V.noHandleType)))
        #expect(try answer(R.createBlob(200, flags: 3, blob: 20, size: UInt64(size), context: 1)) == 0x1100)
        let frame = try #require(try mapped(200, at: 1 << 20))
        // Blue is the seed, green x, red y.
        func draw(_ seed: UInt8) {
            for y in 0..<height {
                for x in 0..<width {
                    let pixel = UInt32(0xFF00_0000) | UInt32(y) << 16 | UInt32(x) << 8 | UInt32(seed)
                    frame.storeBytes(of: pixel, toByteOffset: offset + y * stride + x * 4, as: UInt32.self)
                }
            }
        }
        draw(0x11)
        let scanout = R.request(
            R.header(0x010D) + R.words(0, 0, UInt32(width), UInt32(height), 0, 200, UInt32(width), UInt32(height), 1, 0)
                + R.words(UInt32(stride), 0, 0, 0) + R.words(UInt32(offset), 0, 0, 0))
        #expect(try answer(scanout) == 0x1100)
        #expect(
            try answer(R.request(R.header(0x0104) + R.words(0, 0, UInt32(width), UInt32(height), 200, 0))) == 0x1100)

        let device = try #require(gpu.metalDevice)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        let event = try #require(device.makeSharedEvent())
        func presented(_ value: UInt64) async throws -> [UInt8] {
            let drew = await withCheckedContinuation { continuation in
                gpu.present(into: texture, signal: event, value: value) { continuation.resume(returning: $0) }
            }
            #expect(drew, "\(gpu.counters)")
            return try #require(Self.pixels(of: texture, after: event, value: value))
        }
        func wrong(_ pixels: [UInt8], _ seed: UInt8) -> Int {
            (0..<width * height).filter { index in
                let (x, y) = (index % width, index / width)
                return Array(pixels[index * 4..<index * 4 + 4]) != [seed, UInt8(x), UInt8(y), 0xFF]
            }.count
        }
        #expect(wrong(try await presented(1), 0x11) == 0)

        // The guest draws its next frame into the same memory: the next present reads it with no flush between.
        draw(0x22)
        #expect(wrong(try await presented(2), 0x22) == 0, "read in place, not from a copy")
        #expect(gpu.counters.rendererErrors == 0)
        #expect(region.current.violations.isEmpty)
    }
}
