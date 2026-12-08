import Foundation
import OSMatesTesting
import OSMatesVirgl
import Testing

@testable import OSMatesGPU

// A Windows kernel driver presents by copying between Venus memory and vrend's textures in a virgl context of its own,
// once PIPE_RESOURCE_SET_TYPE gives the memory a format and a layout. Venus memory here is shared memory, which vrend
// types only for a renderer with shared images (ADR-0193 point 11).
extension VirglRendererTests {
    @Test(.enabled(if: VenusBundle.server != nil)) func copiesBetweenVenusMemoryAndTexturesAsAKernelDriverPresents()
        throws
    {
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

        // Venus in context 1, its replies in a blob the test reads.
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

        // A 64 by 32 B8G8R8A8 surface in Venus memory with rows 512 bytes apart from 4 KiB on, as a primary's blob,
        // and 0xA5 everywhere else in the memory.
        let (width, height, stride, offset, size) = (64, 32, 512, 4096, 65536)
        #expect(try venus(V.allocate(20, device: 3, size: UInt64(size), type: 0, exporting: V.noHandleType)))
        #expect(try answer(R.createBlob(200, flags: 3, blob: 20, size: UInt64(size), context: 1)) == 0x1100)
        let surface = try #require(try mapped(200, at: 1 << 20))
        func pixel(_ x: Int, _ y: Int, _ seed: UInt32) -> UInt32 {
            0xFF00_0000 | UInt32(y) << 16 | UInt32(x) << 8 | seed
        }
        func surfacePixel(_ x: Int, _ y: Int) -> UInt32 {
            surface.loadUnaligned(fromByteOffset: offset + y * stride + x * 4, as: UInt32.self)
        }
        surface.initializeMemory(as: UInt8.self, repeating: 0xA5, count: size)
        for y in 0..<height {
            for x in 0..<width {
                surface.storeBytes(of: pixel(x, y, 0x11), toByteOffset: offset + y * stride + x * 4, as: UInt32.self)
            }
        }

        // The kernel driver's virgl context types the blob, as its presents do, and a 3D resource of the same format
        // takes the surface by RESOURCE_COPY_REGION.
        func command(_ code: UInt32, _ length: UInt32) -> UInt32 { code | length << 16 }
        let primary: UInt32 = 1 << 1 | 1 << 3 | 1 << 18 | 1 << 20
        func setType(_ resource: UInt32, stride: Int, offset: Int, modifier: UInt64 = 0) -> [UInt32] {
            [
                command(49, 10), resource, 1, primary, UInt32(width), UInt32(height), 0,
                UInt32(truncatingIfNeeded: modifier), UInt32(modifier >> 32), UInt32(stride), UInt32(offset),
            ]
        }
        func copy(to target: UInt32, at place: (Int, Int), from source: UInt32, box: (Int, Int, Int, Int)) -> [UInt32] {
            [command(17, 13), target, 0, UInt32(place.0), UInt32(place.1), 0, source, 0]
                + [UInt32(box.0), UInt32(box.1), 0, UInt32(box.2), UInt32(box.3), 1]
        }
        let all = (0, 0, width, height)
        #expect(try answer(R.contextCreate(2, name: "present", contextInit: 2)) == 0x1100)
        #expect(try answer(R.request(R.header(0x0202, context: 2) + R.words(200, 0))) == 0x1100)
        #expect(try answer(R.submit(2, setType(200, stride: stride, offset: offset))) == 0x1100)
        #expect(try answer(R.submit(2, setType(200, stride: stride, offset: offset))) == 0x1100, "typed once")
        let texture = R.create3D(8, format: 1, bind: 1 << 1 | 1 << 3, width: UInt32(width), height: UInt32(height))
        #expect(try answer(texture) == 0x1100)
        #expect(try answer(R.attach(8, [(TestRAM.base, UInt32(width * height * 4))])) == 0x1100)
        #expect(try answer(R.request(R.header(0x0202, context: 2) + R.words(8, 0))) == 0x1100)
        #expect(try answer(R.submit(2, copy(to: 8, at: (0, 0), from: 200, box: all))) == 0x1100)
        let box = [0, 0, 0, UInt32(width), UInt32(height), 1]
        #expect(try answer(R.transfer3D(8, box: box, stride: UInt32(width * 4), toHost: false)) == 0x1100)
        func texel(_ index: Int) -> UInt32 { ram.bytes.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self) }
        func fill(_ seed: UInt32) {
            for index in 0..<width * height {
                let value = pixel(index % width, index / width, seed)
                ram.bytes.storeBytes(of: value, toByteOffset: index * 4, as: UInt32.self)
            }
        }
        let wrong = (0..<width * height).filter { texel($0) != pixel($0 % width, $0 / width, 0x11) }
        #expect(wrong.isEmpty, "\(wrong.count) pixels differ, the first at \(wrong.first ?? 0)")

        // The other way: the texture's pixels land in the blob's rows, and nothing else of its memory changes.
        fill(0x22)
        #expect(try answer(R.transfer3D(8, box: box, stride: UInt32(width * 4))) == 0x1100)
        #expect(try answer(R.submit(2, copy(to: 200, at: (0, 0), from: 8, box: all))) == 0x1100)
        let rows = (0..<height).allSatisfy { y in (0..<width).allSatisfy { surfacePixel($0, y) == pixel($0, y, 0x22) } }
        #expect(rows)
        let around = (0..<size).filter { byte in
            let inside = byte >= offset && (byte - offset) / stride < height && (byte - offset) % stride < width * 4
            return !inside && surface.load(fromByteOffset: byte, as: UInt8.self) != 0xA5
        }
        #expect(around.isEmpty, "\(around.count) bytes outside the plane changed, the first at \(around.first ?? 0)")

        // A part of it, as a present of a window's rectangle: 16 by 8 from (8, 4) of the texture to (40, 20).
        fill(0x33)
        #expect(try answer(R.transfer3D(8, box: box, stride: UInt32(width * 4))) == 0x1100)
        #expect(try answer(R.submit(2, copy(to: 200, at: (40, 20), from: 8, box: (8, 4, 16, 8)))) == 0x1100)
        let moved = (0..<height).allSatisfy { y in
            (0..<width).allSatisfy { x in
                let inside = (40..<56).contains(x) && (20..<28).contains(y)
                return surfacePixel(x, y) == (inside ? pixel(x - 32, y - 16, 0x33) : pixel(x, y, 0x22))
            }
        }
        #expect(moved)

        // A plane past the memory's end, rows shorter than the surface's, and a tiled layout are refused, which ends
        // the context that asked.
        let refused: [[UInt32]] = [
            setType(201, stride: stride, offset: size - stride),
            setType(201, stride: width * 4 - 4, offset: 0),
            setType(201, stride: stride, offset: 0, modifier: 0x0100_0000_0000_0001),
        ]
        #expect(try venus(V.allocate(21, device: 3, size: UInt64(size), type: 0, exporting: V.noHandleType)))
        #expect(try answer(R.createBlob(201, flags: 3, blob: 21, size: UInt64(size), context: 1)) == 0x1100)
        for (index, request) in refused.enumerated() {
            let context = UInt32(3 + index)
            #expect(try answer(R.contextCreate(context, name: "refused", contextInit: 2)) == 0x1100)
            #expect(try answer(R.request(R.header(0x0202, context: context) + R.words(201, 0))) == 0x1100)
            #expect(try answer(R.submit(context, request)) == 0x1205, "\(index)")
            #expect(try answer(R.request(R.header(0x0201, context: context))) == 0x1100)
        }
        #expect(gpu.counters.lostContexts == refused.count, "\(gpu.counters)")
        #expect(try answer(R.submit(2, copy(to: 8, at: (0, 0), from: 200, box: all))) == 0x1100, "context 2 goes on")
        #expect(region.current.violations.isEmpty)
    }
}
