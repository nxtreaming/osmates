import Foundation
import Metal
import OSMatesTesting
import OSMatesVirgl
import Testing

@testable import OSMatesGPU

// Needs `make virgl`'s libraries; one renderer lives in a process at a time.
@Suite(.serialized, .timeLimit(.minutes(1)), .enabled(if: ANGLELibraries.folder != nil))
struct VirglRendererTests {
    typealias R = GPURequests

    final class Replies: Sendable {
        let arrived = DispatchSemaphore(value: 0)
        let last = LockedData()

        func take(_ reply: Data) {
            last.set(reply)
            arrived.signal()
        }
    }

    final class LockedData: @unchecked Sendable {
        // `value` is guarded by `lock`.
        private let lock = NSLock()
        private var value = Data()

        func set(_ data: Data) { lock.withLock { value = data } }
        func get() -> Data { lock.withLock { value } }
    }

    func send(_ gpu: VirglGPU, _ request: GPURequest, on queue: GPUQueue = .control, ram: TestRAM) throws -> Data {
        let replies = Replies()
        gpu.execute(request, on: queue, backing: ram.regions(of: request), reply: replies.take)
        try #require(replies.arrived.wait(timeout: .now() + 10) == .success, "no reply")
        return replies.last.get()
    }

    @Test func rendersOnMetal() throws {
        let folder = try #require(ANGLELibraries.folder)
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil)
        try gpu.start { try VirglRenderer(libraries: folder) }
        defer { gpu.stop() }
        let ram = TestRAM()

        for index: UInt32 in 0..<2 {
            let info = try send(gpu, R.request(R.header(0x0108) + R.words(index, 0)), ram: ram)
            #expect(R.type(of: info) == 0x1102)
            let words = (0..<3).map { offset in
                info.withUnsafeBytes {
                    UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 24 + offset * 4, as: UInt32.self))
                }
            }
            #expect(words[0] == index + 1 && words[1] >= 1 && words[2] > 0, "\(words)")
            let capset = try send(gpu, R.request(R.header(0x0109) + R.words(words[0], words[1])), ram: ram)
            #expect(R.type(of: capset) == 0x1103 && capset.count == 24 + Int(words[2]))
        }

        // B8G8R8X8, 64 by 48, through guest pages and back.
        let size = 64 * 48 * 4
        for offset in 0..<size {
            let value = UInt8(truncatingIfNeeded: offset * 7 + offset / 256)
            ram.bytes.storeBytes(of: value, toByteOffset: offset, as: UInt8.self)
        }
        let pattern = Array(UnsafeRawBufferPointer(start: ram.bytes, count: size))
        #expect(R.type(of: try send(gpu, R.create2D(1, format: 2, width: 64, height: 48), ram: ram)) == 0x1100)
        #expect(R.type(of: try send(gpu, R.attach(1, [(TestRAM.base, UInt32(size))]), ram: ram)) == 0x1100)
        let toHost = R.request(R.header(0x0105) + R.words(0, 0, 64, 48) + R.bytes(UInt64(0)) + R.words(1, 0))
        #expect(R.type(of: try send(gpu, toHost, ram: ram)) == 0x1100)
        ram.bytes.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        let back = R.transfer3D(1, box: [0, 0, 0, 64, 48, 1], stride: 64 * 4, toHost: false)
        #expect(R.type(of: try send(gpu, back, ram: ram)) == 0x1100)
        let read = Array(UnsafeRawBufferPointer(start: ram.bytes, count: size))
        let mismatched = (0..<size).filter { $0 % 4 != 3 && read[$0] != pattern[$0] }.count
        #expect(mismatched == 0)

        // A surface, the framebuffer and a clear of a 256 by 256 B8G8R8A8 target to (1, 0.5, 0.25, 1).
        func command(_ code: UInt32, _ object: UInt32, _ length: UInt32) -> UInt32 { code | object << 8 | length << 16 }
        #expect(R.type(of: try send(gpu, R.contextCreate(1, name: "osmates-test"), ram: ram)) == 0x1100)
        let target = R.create3D(8, bind: 1 << 1 | 1 << 3, width: 256, height: 256)
        #expect(R.type(of: try send(gpu, target, ram: ram)) == 0x1100)
        #expect(R.type(of: try send(gpu, R.request(R.header(0x0202, context: 1) + R.words(8, 0)), ram: ram)) == 0x1100)
        var stream: [UInt32] = [command(1, 8, 5), 1, 8, 1, 0, 0]
        stream += [command(5, 0, 3), 1, 0, 1]
        stream += [command(7, 0, 8), 1 << 2] + [1, 0.5, 0.25, 1].map { Float($0).bitPattern } + [0, 0, 0]
        let cleared = try send(gpu, R.submit(1, stream, fence: 1 << 33), ram: ram)
        #expect(R.type(of: cleared) == 0x1100 && R.fence(of: cleared) == 1 << 33)
        #expect(R.type(of: try send(gpu, R.attach(8, [(TestRAM.base, 256 * 256 * 4)]), ram: ram)) == 0x1100)
        let pixels = R.transfer3D(8, box: [0, 0, 0, 256, 256, 1], stride: 256 * 4, toHost: false)
        #expect(R.type(of: try send(gpu, pixels, ram: ram)) == 0x1100)
        let first = Array(UnsafeRawBufferPointer(start: ram.bytes, count: 4))
        #expect(abs(Int(first[0]) - 64) <= 1 && abs(Int(first[1]) - 128) <= 1, "\(first)")
        #expect(first[2] == 255 && first[3] == 255, "\(first)")

        let counters = gpu.counters
        #expect(counters.rendererErrors == 0 && counters.lostContexts == 0 && counters.fencesCompleted == 1)
    }

    // Red and green at (x + 4) / 8 and (y + 4) / 8: a uint buffer, then 32, 8 and 16-bit constants of zero stride.
    @Test func drawsIntegerAttributes() throws {
        let folder = try #require(ANGLELibraries.folder)
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil)
        try gpu.start { try VirglRenderer(libraries: folder) }
        defer { gpu.stop() }
        let ram = TestRAM()
        typealias S = VirglStream

        #expect(R.type(of: try send(gpu, R.contextCreate(1, name: "osmates-integers"), ram: ram)) == 0x1100)
        let resources = [
            R.create3D(8, bind: 1 << 1 | 1 << 3, width: 80, height: 16),
            R.create3D(10, target: 0, format: 64, bind: 1 << 4, width: 240, height: 1),
            R.create3D(11, target: 0, format: 64, bind: 1 << 4, width: 24, height: 1),
            R.create3D(12, target: 0, format: 64, bind: 1 << 4, width: 32, height: 1),
        ]
        for (resource, id) in zip(resources, [UInt32(8), 10, 11, 12]) {
            #expect(R.type(of: try send(gpu, resource, ram: ram)) == 0x1100)
            let attach = R.request(R.header(0x0202, context: 1) + R.words(id, 0))
            #expect(R.type(of: try send(gpu, attach, ram: ram)) == 0x1100)
        }

        let vertex = """
            VERT
            DCL IN[0]
            DCL IN[1]
            DCL OUT[0], POSITION
            DCL OUT[1], GENERIC[0]
            DCL TEMP[0]
            IMM[0] FLT32 {    0.0000,     1.0000,     0.0000,     0.0000}
            MOV TEMP[0].xy, IN[0].xyxx
            MOV TEMP[0].zw, IMM[0].xxxy
            MOV OUT[0], TEMP[0]
            MOV OUT[1], IN[1]
            END
            """
        let fragment = """
            FRAG
            DCL IN[0], GENERIC[0], CONSTANT
            DCL OUT[0], COLOR
            DCL TEMP[0]
            IMM[0] FLT32 {    4.0000,     0.1250,     0.0000,     1.0000}
            I2F TEMP[0].xy, IN[0].xyxx
            ADD TEMP[0].xy, TEMP[0].xyxx, IMM[0].xxxx
            MUL TEMP[0].xy, TEMP[0].xyxx, IMM[0].yyyy
            MOV TEMP[0].z, IMM[0].zzzz
            MOV TEMP[0].w, IMM[0].wwww
            MOV OUT[0], TEMP[0]
            END
            """
        func quad(_ column: Int) -> [Float] {
            let left = Float(column) * 0.4 - 1
            return [left, -1, left + 0.4, -1, left + 0.4, 1, left, -1, left + 0.4, 1, left, 1]
        }
        var stream = S.command(1, 8, [1, 8, 1, 0, 0])
        stream += S.command(1, 1, [2, 0, 0, 0xF << 27] + [UInt32](repeating: 0, count: 7))
        stream += S.command(1, 3, [3, 0, 0, 0, 0])
        stream += S.command(1, 2, [4, 1 << 1 | 1 << 29] + S.floats(1) + [0, 0] + S.floats(1) + [0, 0, 0])
        // Positions as R32G32_FLOAT from buffer 0, then the integer from buffer 1 at an offset, in a format.
        let elements: [(handle: UInt32, offset: UInt32, format: UInt32)] = [
            (5, 0, 193), (13, 0, 180), (14, 4, 190), (15, 0, 181),
        ]
        for element in elements {
            stream += S.command(1, 5, [element.handle, 0, 0, 0, 29, element.offset, 0, 1, element.format])
        }
        stream += S.shader(6, type: 0, vertex) + S.shader(7, type: 1, fragment)
        stream += S.command(2, 1, [2]) + S.command(2, 3, [3]) + S.command(2, 2, [4])
        stream += S.command(31, 0, [6, 0]) + S.command(31, 0, [7, 1])
        stream += S.command(5, 0, [1, 0, 1])
        stream += S.command(4, 0, [0] + S.floats(40, 8, 0.5, 40, 8, 0.5))
        stream += S.inlineWrite(10, S.floats((0..<5).flatMap(quad)))
        stream += S.inlineWrite(11, [UInt32](repeating: 1, count: 6))
        // 3; 2, 1, 9, 11 as bytes; -3, -1 as 16 bits after four bytes the element skips; -2 in the last byte.
        stream += S.inlineWrite(12, [3, 0, 0, 0, 0x0B09_0102, 0x7F7F_7F7F, 0xFFFF_FFFD, 0xFE7F_7F7F])
        stream += S.command(7, 0, [1 << 2] + S.floats(0, 0, 0, 1) + [0, 0, 0])
        let draw = S.command(8, 0, [0, 6, 4, 0, 1, 0, 0, 0, 0, 0, 5, 0])
        // Each column: its elements, buffer 0 at its quad, and buffer 1 with its stride and offset.
        let columns: [(elements: UInt32, stride: UInt32, buffer: UInt32, offset: UInt32)] = [
            (5, 4, 11, 0), (5, 0, 12, 0), (13, 0, 12, 16), (14, 0, 12, 20), (15, 0, 12, 31),
        ]
        for (index, column) in columns.enumerated() {
            stream += S.command(2, 5, [column.elements])
            stream += S.command(6, 0, [8, UInt32(index * 48), 10, column.stride, column.offset, column.buffer])
            stream += draw
        }
        let drew = try send(gpu, R.submit(1, stream, fence: 9), ram: ram)
        #expect(R.type(of: drew) == 0x1100 && R.fence(of: drew) == 9)

        #expect(R.type(of: try send(gpu, R.attach(8, [(TestRAM.base, 80 * 16 * 4)]), ram: ram)) == 0x1100)
        let back = R.transfer3D(8, box: [0, 0, 0, 80, 16, 1], stride: 80 * 4, toHost: false)
        #expect(R.type(of: try send(gpu, back, ram: ram)) == 0x1100)
        let pixels = Array(UnsafeRawBufferPointer(start: ram.bytes, count: 80 * 16 * 4))
        func channels(_ column: Int) -> [Int] {
            let offset = (8 * 80 + column * 16 + 8) * 4
            return [Int(pixels[offset + 2]), Int(pixels[offset + 1])]
        }
        func shade(_ value: Int) -> Int { Int((Double(value + 4) / 8 * 255).rounded()) }
        let expected = [(1, 0), (3, 0), (2, 1), (-3, -1), (-2, 0)]
        for (column, (x, y)) in expected.enumerated() {
            let drawn = channels(column)
            #expect(abs(drawn[0] - shade(x)) <= 1 && abs(drawn[1] - shade(y)) <= 1, "column \(column) drew \(drawn)")
        }
        #expect(gpu.counters.rendererErrors == 0 && gpu.counters.lostContexts == 0)
    }

    // VIRGL2's caps as virgl_hw.h lays them out: what Mesa reads before it offers a sample count above 1.
    @Test func offersMultisampling() throws {
        let folder = try #require(ANGLELibraries.folder)
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil)
        try gpu.start { try VirglRenderer(libraries: folder) }
        defer { gpu.stop() }
        let ram = TestRAM()

        let info = try send(gpu, R.request(R.header(0x0108) + R.words(1, 0)), ram: ram)
        let version = info.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 28, as: UInt32.self))
        }
        let caps = try send(gpu, R.request(R.header(0x0109) + R.words(2, version)), ram: ram)
        try #require(R.type(of: caps) == 0x1103 && caps.count >= 24 + 800)
        func word(_ offset: Int) -> UInt32 {
            caps.withUnsafeBytes {
                UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 24 + offset, as: UInt32.self))
            }
        }
        #expect(word(260) & 1 << 14 != 0, "bset.texture_multisample")
        #expect(word(284) >= 4, "max_samples is \(word(284))")
        // supported_multisample_formats: B8G8R8A8_UNORM, 1, and S8_UINT_Z24_UNORM, 20, which EGL configurations take.
        #expect(
            word(768) & 1 << 1 != 0 && word(768) & 1 << 20 != 0, "multisample formats \(String(word(768), radix: 2))")
        // No VIRGL_CAP_V2_IMPLICIT_MSAA: ANGLE leaves a render-to-texture framebuffer incomplete.
        #expect(word(688) & 1 << 6 == 0, "capability_bits_v2 \(String(word(688), radix: 2))")
    }

    // Mesa's virgl driver waits for a query's result until the host writes it, so a timer query the caps offer has to
    // be answered. ANGLE on Metal counts timestamps in 0 bits, and KWin waited for one with the screen black.
    @Test func answersTheTimerQueriesItOffers() throws {
        let folder = try #require(ANGLELibraries.folder)
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil)
        try gpu.start { try VirglRenderer(libraries: folder) }
        defer { gpu.stop() }
        let ram = TestRAM()
        typealias S = VirglStream

        let info = try send(gpu, R.request(R.header(0x0108) + R.words(1, 0)), ram: ram)
        let version = info.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 28, as: UInt32.self))
        }
        let caps = try send(gpu, R.request(R.header(0x0109) + R.words(2, version)), ram: ram)
        try #require(R.type(of: caps) == 0x1103 && caps.count >= 24 + 264)
        let bset = caps.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 24 + 260, as: UInt32.self))
        }
        guard bset & 1 << 12 != 0 else { return }

        // The query's state as Mesa's driver keeps it: 16 bytes of a buffer of custom bind, in guest memory.
        #expect(R.type(of: try send(gpu, R.contextCreate(1, name: "osmates-queries"), ram: ram)) == 0x1100)
        let state = R.create3D(5, target: 0, format: 64, bind: 1 << 17, width: 16, height: 1)
        #expect(R.type(of: try send(gpu, state, ram: ram)) == 0x1100)
        #expect(R.type(of: try send(gpu, R.attach(5, [(TestRAM.base, 16)]), ram: ram)) == 0x1100)
        #expect(R.type(of: try send(gpu, R.request(R.header(0x0202, context: 1) + R.words(5, 0)), ram: ram)) == 0x1100)
        ram.bytes.storeBytes(of: UInt32(2), as: UInt32.self)
        // A timestamp query, ended and asked for as glQueryCounter and glGetQueryObject send them.
        let query = S.command(1, 9, [1, 2, 0, 5]) + S.command(20, 0, [1]) + S.command(21, 0, [1, 0])
        #expect(R.type(of: try send(gpu, R.submit(1, query), ram: ram)) == 0x1100)
        // vrend looks at waiting queries as fences retire.
        for fence in UInt64(1)...200 where ram.bytes.load(as: UInt32.self) != 1 {
            #expect(R.type(of: try send(gpu, R.submit(1, S.command(0, 0, []), fence: fence), ram: ram)) == 0x1100)
        }
        #expect(ram.bytes.load(as: UInt32.self) == 1, "the query's state is \(ram.bytes.load(as: UInt32.self))")
        #expect(gpu.counters.rendererErrors == 0 && gpu.counters.lostContexts == 0)
    }

    // A 4-sample 32 by 16 target: the left half white through the sample mask 0b0101, the right half a triangle.
    @Test func drawsAndResolvesMultisampledTargets() throws {
        let folder = try #require(ANGLELibraries.folder)
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil)
        try gpu.start { try VirglRenderer(libraries: folder) }
        defer { gpu.stop() }
        let ram = TestRAM()
        typealias S = VirglStream

        #expect(R.type(of: try send(gpu, R.contextCreate(1, name: "osmates-msaa"), ram: ram)) == 0x1100)
        // The 4-sample target; a resolve in its format, which glBlitFramebuffer does, and one in B8G8R8X8 and one of
        // its samples, which shaders reading the samples do.
        let resources = [
            R.create3D(8, bind: 1 << 1 | 1 << 3, width: 32, height: 16, samples: 4),
            R.create3D(9, bind: 1 << 1 | 1 << 3, width: 32, height: 16),
            R.create3D(10, target: 0, format: 64, bind: 1 << 4, width: 96, height: 1),
            R.create3D(11, format: 2, bind: 1 << 1 | 1 << 3, width: 32, height: 16),
            R.create3D(12, bind: 1 << 1 | 1 << 3, width: 32, height: 16),
        ]
        for (resource, id) in zip(resources, [UInt32(8), 9, 10, 11, 12]) {
            #expect(R.type(of: try send(gpu, resource, ram: ram)) == 0x1100)
            let attach = R.request(R.header(0x0202, context: 1) + R.words(id, 0))
            #expect(R.type(of: try send(gpu, attach, ram: ram)) == 0x1100)
        }
        let array = R.create3D(13, target: 7, bind: 1 << 1 | 1 << 3, width: 32, height: 16, arraySize: 2, samples: 4)
        #expect(R.type(of: try send(gpu, array, ram: ram)) != 0x1100, "no 2D array has samples on this host")
        // Within the device's own limit, above what any Mac GPU has.
        let tooMany = R.create3D(14, bind: 1 << 1 | 1 << 3, width: 32, height: 16, samples: 16)
        #expect(R.type(of: try send(gpu, tooMany, ram: ram)) != 0x1100, "16 samples of B8G8R8A8")
        #expect(gpu.counters.rendererErrors == 2)

        let vertex = """
            VERT
            DCL IN[0]
            DCL OUT[0], POSITION
            DCL TEMP[0]
            IMM[0] FLT32 {    0.0000,     1.0000,     0.0000,     0.0000}
            MOV TEMP[0].xy, IN[0].xyxx
            MOV TEMP[0].zw, IMM[0].xxxy
            MOV OUT[0], TEMP[0]
            END
            """
        let white = """
            FRAG
            DCL OUT[0], COLOR
            IMM[0] FLT32 {    1.0000,     1.0000,     1.0000,     1.0000}
            MOV OUT[0], IMM[0]
            END
            """
        // Red is sample 0 of the pixel, green sample 1.
        let samples = """
            FRAG
            DCL IN[0], POSITION, LINEAR
            DCL OUT[0], COLOR
            DCL SAMP[0]
            DCL SVIEW[0], 2D_MSAA, FLOAT
            DCL TEMP[0..2]
            IMM[0] INT32 {0, 1, 0, 0}
            IMM[1] FLT32 {    0.0000,     1.0000,     0.0000,     0.0000}
            F2I TEMP[0].xy, IN[0].xyyy
            MOV TEMP[0].w, IMM[0].xxxx
            TXF TEMP[1], TEMP[0], SAMP[0], 2D_MSAA
            MOV TEMP[0].w, IMM[0].yyyy
            TXF TEMP[2], TEMP[0], SAMP[0], 2D_MSAA
            MOV TEMP[1].y, TEMP[2].xxxx
            MOV TEMP[1].zw, IMM[1].xxxy
            MOV OUT[0], TEMP[1]
            END
            """
        var stream = S.command(1, 8, [1, 8, 1, 0, 0]) + S.command(1, 8, [5, 12, 1, 0, 0])
        stream += S.command(1, 1, [2, 0, 0, 0xF << 27] + [UInt32](repeating: 0, count: 7))
        stream += S.command(1, 3, [3, 0, 0, 0, 0])
        // Multisample on, which enables the sample mask.
        stream += S.command(1, 2, [4, 1 << 1 | 1 << 25 | 1 << 29] + S.floats(1) + [0, 0] + S.floats(1) + [0, 0, 0])
        stream += S.command(1, 5, [6, 0, 0, 0, 29])
        stream += S.shader(7, type: 0, vertex) + S.shader(8, type: 1, white) + S.shader(9, type: 1, samples)
        stream += S.command(2, 1, [2]) + S.command(2, 3, [3]) + S.command(2, 2, [4]) + S.command(2, 5, [6])
        stream += S.command(31, 0, [7, 0]) + S.command(31, 0, [8, 1])
        stream += S.command(5, 0, [1, 0, 1])
        stream += S.command(4, 0, [0] + S.floats(16, 8, 0.5, 16, 8, 0.5))
        // The left half as two triangles, then a triangle whose long edge crosses the right half's rows.
        let left: [Float] = [-1, -1, 0, -1, 0, 1, -1, -1, 0, 1, -1, 1]
        let right: [Float] = [0, -1, 1, -1, 0.9, 1]
        stream += S.inlineWrite(10, S.floats(left + right))
        stream += S.command(6, 0, [8, 0, 10])
        stream += S.command(7, 0, [1 << 2] + S.floats(0, 0, 0, 1) + [0, 0, 0])
        stream += S.command(24, 0, [0b0101])
        stream += S.command(8, 0, [0, 6, 4, 0, 1, 0, 0, 0, 0, 0, 5, 0])
        stream += S.command(24, 0, [0xFFFF_FFFF])
        stream += S.command(8, 0, [6, 3, 4, 0, 1, 0, 0, 0, 0, 6, 8, 0])
        // Resolves: same format, then into B8G8R8X8, which the blitter's shader does on OpenGL ES.
        func blit(_ destination: UInt32, format: UInt32) -> [UInt32] {
            S.command(16, 0, [0xF, 0, 0, destination, 0, format, 0, 0, 0, 32, 16, 1, 8, 0, 1, 0, 0, 0, 32, 16, 1])
        }
        stream += blit(9, format: 1) + blit(11, format: 2)
        // Each pixel's first two samples into resource 12, through a shader that reads the multisample texture.
        stream += S.command(1, 6, [10, 8, 1, 0, 0, 0 | 1 << 3 | 2 << 6 | 3 << 9])
        stream += S.command(10, 0, [1, 0, 10])
        stream += S.command(31, 0, [9, 1])
        stream += S.command(5, 0, [1, 0, 5])
        stream += S.command(8, 0, [0, 6, 4, 0, 1, 0, 0, 0, 0, 0, 5, 0])
        let drew = try send(gpu, R.submit(1, stream, fence: 3), ram: ram)
        #expect(R.type(of: drew) == 0x1100 && R.fence(of: drew) == 3)

        func read(_ resource: UInt32) throws -> [UInt8] {
            #expect(R.type(of: try send(gpu, R.attach(resource, [(TestRAM.base, 32 * 16 * 4)]), ram: ram)) == 0x1100)
            let back = R.transfer3D(resource, box: [0, 0, 0, 32, 16, 1], stride: 32 * 4, toHost: false)
            #expect(R.type(of: try send(gpu, back, ram: ram)) == 0x1100)
            return Array(UnsafeRawBufferPointer(start: ram.bytes, count: 32 * 16 * 4))
        }
        let resolved = try read(9)
        let converted = try read(11)
        let sampled = try read(12)
        func pixel(_ pixels: [UInt8], _ x: Int, _ y: Int) -> [Int] {
            (0..<3).map { Int(pixels[(y * 32 + x) * 4 + $0]) }
        }
        let leftHalf = (0..<16).flatMap { y in (0..<16).map { (x: $0, y: y) } }
        let rightHalf = (0..<16).flatMap { y in (16..<32).map { (x: $0, y: y) } }
        let notHalf = leftHalf.filter { point in pixel(resolved, point.x, point.y).contains { abs($0 - 128) > 2 } }
        #expect(notHalf.isEmpty, "two of four samples white: \(notHalf.prefix(4).map { pixel(resolved, $0.x, $0.y) })")
        let edges = rightHalf.filter { point in
            pixel(resolved, point.x, point.y).allSatisfy { (32...223).contains($0) }
        }
        #expect(edges.count >= 4, "partly covered pixels along the edge: \(edges.count)")
        let differing = (leftHalf + rightHalf).filter { point in
            zip(pixel(resolved, point.x, point.y), pixel(converted, point.x, point.y)).contains { abs($0 - $1) > 2 }
        }
        #expect(differing.isEmpty, "the shader's resolve differs at \(differing.prefix(4))")
        let mixed = leftHalf.filter { pixel(sampled, $0.x, $0.y) != [0, 0, 255] }
        #expect(mixed.isEmpty, "samples 0 and 1 read \(mixed.prefix(4).map { pixel(sampled, $0.x, $0.y) })")

        #expect(gpu.counters.rendererErrors == 2 && gpu.counters.lostContexts == 0, "the two refused resources alone")
    }

    // A stream past vrend's limits ends its context alone; a context that goes lets go of its share; the renderer draws on.
    @Test func endsAContextPastTheRenderersLimits() throws {
        let folder = try #require(ANGLELibraries.folder)
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil)
        try gpu.start {
            try VirglRenderer(
                libraries: folder, context: .init(subContexts: 2, objects: 3, shaderBytes: 1 << 16),
                total: .init(subContexts: 4, objects: 5, shaderBytes: 1 << 17))
        }
        defer { gpu.stop() }
        let ram = TestRAM()
        typealias S = VirglStream
        func blend(_ handle: UInt32) -> [UInt32] { S.command(1, 1, [handle] + [UInt32](repeating: 0, count: 10)) }
        func submit(_ context: UInt32, _ stream: [UInt32]) throws -> UInt32 {
            R.type(of: try send(gpu, R.submit(context, stream), ram: ram))
        }

        for context: UInt32 in 1...2 {
            #expect(R.type(of: try send(gpu, R.contextCreate(context), ram: ram)) == 0x1100)
        }
        #expect(try submit(1, blend(1) + blend(2) + blend(3)) == 0x1100)
        #expect(try submit(1, blend(2)) == 0x1100, "a handle in use is replaced")
        #expect(try submit(1, blend(4)) == 0x1205, "a fourth object in one context")
        #expect(try submit(1, S.command(3, 1, [1])) == 0x1200, "a lost context")
        #expect(try submit(2, blend(1) + blend(2)) == 0x1100)
        #expect(try submit(2, blend(3)) == 0x1205, "a sixth object of all contexts")
        #expect(gpu.counters.lostContexts == 2)

        #expect(R.type(of: try send(gpu, R.request(R.header(0x0201, context: 1)), ram: ram)) == 0x1100)
        #expect(R.type(of: try send(gpu, R.contextCreate(3), ram: ram)) == 0x1100)
        #expect(try submit(3, blend(1) + blend(2) + blend(3)) == 0x1100, "the first context's objects went with it")
        #expect(try submit(3, S.command(29, 0, [1])) == 0x1100)
        #expect(try submit(3, S.command(29, 0, [2])) == 0x1205, "a third GL context in one context")
        #expect(R.type(of: try send(gpu, R.contextCreate(4), ram: ram)) == 0x1100)
        #expect(R.type(of: try send(gpu, R.contextCreate(5), ram: ram)) == 0x1200, "a fifth GL context of all")
        for context: UInt32 in 2...3 {
            #expect(R.type(of: try send(gpu, R.request(R.header(0x0201, context: context)), ram: ram)) == 0x1100)
        }

        // Context 4 still clears a 16 by 16 target to (1, 0.5, 0.25, 1).
        let target = R.create3D(8, bind: 1 << 1 | 1 << 3, width: 16, height: 16)
        #expect(R.type(of: try send(gpu, target, ram: ram)) == 0x1100)
        #expect(R.type(of: try send(gpu, R.request(R.header(0x0202, context: 4) + R.words(8, 0)), ram: ram)) == 0x1100)
        let clear =
            S.command(1, 8, [1, 8, 1, 0, 0]) + S.command(5, 0, [1, 0, 1])
            + S.command(7, 0, [1 << 2] + S.floats(1, 0.5, 0.25, 1) + [0, 0, 0])
        #expect(try submit(4, clear) == 0x1100)
        #expect(R.type(of: try send(gpu, R.attach(8, [(TestRAM.base, 16 * 16 * 4)]), ram: ram)) == 0x1100)
        let back = R.transfer3D(8, box: [0, 0, 0, 16, 16, 1], stride: 16 * 4, toHost: false)
        #expect(R.type(of: try send(gpu, back, ram: ram)) == 0x1100)
        let first = Array(UnsafeRawBufferPointer(start: ram.bytes, count: 4))
        #expect(abs(Int(first[0]) - 64) <= 1 && abs(Int(first[1]) - 128) <= 1 && first[2] == 255, "\(first)")
        #expect(gpu.counters.lostContexts == 3)
    }

    static let shaderText = """
        FRAG
        DCL OUT[0], COLOR
        IMM[0] FLT32 {    1.0000,     1.0000,     1.0000,     1.0000}
        MOV OUT[0], IMM[0]
        END
        """

    // The text's first words, as the first part of a shader that declares `length` bytes and `tokens` tokens.
    static func shader(_ handle: UInt32, length: UInt32, tokens: UInt32 = 300) -> [UInt32] {
        let whole = VirglStream.shader(handle, type: 1, shaderText)
        return VirglStream.command(1, 4, [handle, 1, length, tokens, 0] + whole[6...])
    }

    // A shader holds its declared text, twice while it arrives, and its tokens while vrend parses them.
    @Test func boundsShaderTextInTheRenderer() throws {
        let folder = try #require(ANGLELibraries.folder)
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil)
        try gpu.start {
            try VirglRenderer(
                libraries: folder, context: .init(subContexts: 8, objects: 64, shaderBytes: 4096),
                total: .init(subContexts: 16, objects: 128, shaderBytes: 8192))
        }
        defer { gpu.stop() }
        let ram = TestRAM()
        typealias S = VirglStream
        let text = Self.shaderText
        func submit(_ context: UInt32, _ stream: [UInt32]) throws -> UInt32 {
            R.type(of: try send(gpu, R.submit(context, stream), ram: ram))
        }

        for context: UInt32 in 1...3 {
            #expect(R.type(of: try send(gpu, R.contextCreate(context), ram: ram)) == 0x1100)
        }
        #expect(try submit(1, S.shader(1, type: 1, text)) == 0x1100)
        #expect(try submit(1, Self.shader(2, length: 2048)) == 0x1205, "2048 bytes in the object and in the buffer")
        #expect(try submit(2, Self.shader(1, length: 1024)) == 0x1100, "a long shader that fits twice")
        let whole = UInt32(text.utf8.count + 1)
        #expect(try submit(3, Self.shader(1, length: whole, tokens: 1 << 20)) == 0x1205, "4 MiB of tokens")
        #expect(gpu.counters.lostContexts == 2)
    }

    // One shader declares no more text and tokens than Mesa writes, however much room its context has.
    @Test func boundsOneShaderInTheRenderer() throws {
        #expect(VirglRenderer.ShaderLimits.mesa == .init(textBytes: 16 << 20, tokens: 1 << 24))
        let folder = try #require(ANGLELibraries.folder)
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil)
        try gpu.start {
            try VirglRenderer(libraries: folder, shader: .init(textBytes: 4096, tokens: 300))
        }
        defer { gpu.stop() }
        let ram = TestRAM()
        typealias S = VirglStream
        let text = Self.shaderText
        func submit(_ context: UInt32, _ stream: [UInt32]) throws -> UInt32 {
            R.type(of: try send(gpu, R.submit(context, stream), ram: ram))
        }

        for context: UInt32 in 1...4 {
            #expect(R.type(of: try send(gpu, R.contextCreate(context), ram: ram)) == 0x1100)
        }
        #expect(try submit(1, S.shader(1, type: 1, text)) == 0x1100)
        #expect(try submit(2, Self.shader(1, length: 4096)) == 0x1100, "a long shader of the largest text")
        #expect(try submit(3, Self.shader(1, length: 4097)) == 0x1205, "4100 bytes, in whole words")
        let whole = UInt32(text.utf8.count + 1)
        #expect(try submit(4, Self.shader(1, length: whole, tokens: 301)) == 0x1205, "a token more")
        #expect(try submit(1, S.shader(2, type: 1, text)) == 0x1100, "the first context goes on")
        #expect(gpu.counters.lostContexts == 2)
    }

    // Read at its size and at twice it, and drawn into a Metal texture behind a shared event, as a drawable is.
    @Test func drawsItsScanoutOnMetal() async throws {
        let folder = try #require(ANGLELibraries.folder)
        let gpu = VirglGPU(width: 64, height: 48, edid: nil)
        try gpu.start { try VirglRenderer(libraries: folder) }
        defer { gpu.stop() }
        let ram = TestRAM()

        // B8G8R8X8 whose blue follows x, green y and red falls with x: a flip or a swap of channels shows.
        let (width, height) = (64, 48)
        func expected(_ x: Int, _ y: Int) -> [UInt8] { [UInt8(x * 4), UInt8(y * 5), UInt8(255 - x * 2)] }
        for y in 0..<height {
            for x in 0..<width {
                for (index, value) in (expected(x, y) + [0]).enumerated() {
                    ram.bytes.storeBytes(of: value, toByteOffset: (y * width + x) * 4 + index, as: UInt8.self)
                }
            }
        }
        let size = UInt32(width * height * 4)
        let scanout: [GPURequest] = [
            R.create2D(1, format: 2, width: 64, height: 48), R.attach(1, [(TestRAM.base, size)]),
            R.request(R.header(0x0105) + R.words(0, 0, 64, 48) + R.bytes(UInt64(0)) + R.words(1, 0)),
            R.request(R.header(0x0103) + R.words(0, 0, 64, 48, 0, 1)),
            R.request(R.header(0x0104) + R.words(0, 0, 64, 48, 1, 0)),
        ]
        for request in scanout {
            #expect(R.type(of: try send(gpu, request, ram: ram)) == 0x1100)
        }

        func pixel(_ pixels: [UInt8], width: Int, _ x: Int, _ y: Int) -> [UInt8] {
            Array(pixels[(y * width + x) * 4..<(y * width + x) * 4 + 3])
        }
        let same = [UInt8](try #require(await gpu.read(width: 64, height: 48)).bytes)
        for (x, y) in [(0, 0), (63, 0), (0, 47), (63, 47), (17, 29)] {
            #expect(pixel(same, width: 64, x, y) == expected(x, y), "(\(x), \(y)), the first row at the top")
        }
        let twice = [UInt8](try #require(await gpu.read(width: 128, height: 96)).bytes)
        for (x, y) in [(0, 0), (63, 47), (17, 29)] {
            for (across, down) in [(0, 0), (1, 0), (0, 1), (1, 1)] {
                #expect(pixel(twice, width: 128, x * 2 + across, y * 2 + down) == expected(x, y), "a whole square")
            }
        }

        // A 64 by 64 B8G8R8A8 cursor, opaque white in its first two rows' first four pixels, at (10, 12).
        let cursorBase = 1 << 16
        ram.bytes.advanced(by: cursorBase).initializeMemory(as: UInt8.self, repeating: 0, count: 64 * 64 * 4)
        for row in 0..<2 {
            ram.bytes.advanced(by: cursorBase + row * 64 * 4).initializeMemory(
                as: UInt8.self, repeating: 255, count: 4 * 4)
        }
        let cursor: [GPURequest] = [
            R.create2D(2, format: 1, width: 64, height: 64),
            R.attach(2, [(TestRAM.base + UInt64(cursorBase), 64 * 64 * 4)]),
            R.request(R.header(0x0105) + R.words(0, 0, 64, 64) + R.bytes(UInt64(0)) + R.words(2, 0)),
        ]
        for request in cursor {
            #expect(R.type(of: try send(gpu, request, ram: ram)) == 0x1100)
        }
        let placed = try send(
            gpu, R.request(R.header(0x0300) + R.words(0, 10, 12, 0, 2, 0, 0, 0)), on: .cursor, ram: ram)
        #expect(R.type(of: placed) == 0x1100)
        let pointed = [UInt8](try #require(await gpu.read(width: 64, height: 48)).bytes)
        for (x, y) in [(10, 12), (13, 12), (10, 13), (13, 13)] {
            #expect(pixel(pointed, width: 64, x, y) == [255, 255, 255], "(\(x), \(y)) under the cursor")
        }
        for (x, y) in [(9, 12), (14, 12), (10, 14), (10, 11)] {
            #expect(pixel(pointed, width: 64, x, y) == expected(x, y), "(\(x), \(y)) beside the cursor")
        }

        // The window's drawable is private to the GPU; a blit after the event reads it here.
        let device = try #require(gpu.metalDevice)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 128, height: 96, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        let event = try #require(device.makeSharedEvent())
        let drew = await withCheckedContinuation { continuation in
            gpu.present(into: texture, signal: event, value: 7) { continuation.resume(returning: $0) }
        }
        #expect(drew)
        let presented = try #require(Self.pixels(of: texture, after: event, value: 7), "the event comes once it drew")
        let read = [UInt8](try #require(await gpu.read(width: 128, height: 96)).bytes)
        let differing = (0..<presented.count).filter { $0 % 4 != 3 && presented[$0] != read[$0] }
        #expect(differing.isEmpty, "the drawable shows what a read at its size gives")
        #expect(pixel(presented, width: 128, 22, 25) == [255, 255, 255], "the cursor")
        #expect(pixel(presented, width: 128, 2, 2) == expected(1, 1))

        let counters = gpu.counters
        #expect(counters.rendererErrors == 0 && counters.flushes == 1)
    }

    // ADR-0193: a scanout of a guest blob, B8G8R8X8 and R8G8B8X8, drawn from its copy at its size and into a drawable.
    @Test func drawsAScanoutOfABlobFromItsCopy() async throws {
        let folder = try #require(ANGLELibraries.folder)
        let gpu = VirglGPU(width: 64, height: 48, edid: nil)
        try gpu.start { try VirglRenderer(libraries: folder) }
        defer { gpu.stop() }
        gpu.driverReady(features: .offered)
        let ram = TestRAM()

        // A 128 by 64 framebuffer whose blue follows x, green y and red falls with x; the scanout shows 64 by 48 of it
        // from (16, 8).
        func expected(_ x: Int, _ y: Int) -> [UInt8] { [UInt8(x * 2), UInt8(y * 3), UInt8(255 - x)] }
        for y in 0..<64 {
            for x in 0..<128 {
                for (index, value) in (expected(x, y) + [0]).enumerated() {
                    ram.bytes.storeBytes(of: value, toByteOffset: (y * 128 + x) * 4 + index, as: UInt8.self)
                }
            }
        }
        let blob = R.createBlob(
            1, memory: 1, flags: 0, blob: 0, size: 32768, entries: [(TestRAM.base, 32768)], context: 0)
        #expect(R.type(of: try send(gpu, blob, ram: ram)) == 0x1100)
        func scanout(format: UInt32) -> GPURequest {
            R.request(
                R.header(0x010D) + R.words(16, 8, 64, 48, 0, 1, 128, 64, format, 0) + R.words(512, 0, 0, 0)
                    + R.words(0, 0, 0, 0))
        }
        func pixel(_ pixels: [UInt8], width: Int, _ x: Int, _ y: Int) -> [UInt8] {
            Array(pixels[(y * width + x) * 4..<(y * width + x) * 4 + 3])
        }
        #expect(R.type(of: try send(gpu, scanout(format: 2), ram: ram)) == 0x1100)
        let read = [UInt8](try #require(await gpu.read(width: 64, height: 48)).bytes)
        for (x, y) in [(0, 0), (63, 0), (0, 47), (63, 47), (17, 29)] {
            #expect(pixel(read, width: 64, x, y) == expected(x + 16, y + 8), "(\(x), \(y)), the first row at the top")
        }

        // R8G8B8X8 reads the same bytes with red and blue the other way round.
        #expect(R.type(of: try send(gpu, scanout(format: 134), ram: ram)) == 0x1100)
        let swapped = [UInt8](try #require(await gpu.read(width: 64, height: 48)).bytes)
        #expect(pixel(swapped, width: 64, 5, 7) == Array(expected(21, 15).reversed()))

        // A flush copies what the guest drew since.
        for x in 16..<80 {
            ram.bytes.storeBytes(of: UInt8(0x11), toByteOffset: (8 * 128 + x) * 4 + 1, as: UInt8.self)
        }
        let flush = R.request(R.header(0x0104) + R.words(0, 0, 128, 64, 1, 0))
        #expect(R.type(of: try send(gpu, flush, ram: ram)) == 0x1100)
        let flushed = [UInt8](try #require(await gpu.read(width: 64, height: 48)).bytes)
        #expect(pixel(flushed, width: 64, 3, 0)[1] == 0x11)
        #expect(pixel(flushed, width: 64, 3, 1) == pixel(swapped, width: 64, 3, 1))

        let device = try #require(gpu.metalDevice)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 128, height: 96, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        let event = try #require(device.makeSharedEvent())
        let drew = await withCheckedContinuation { continuation in
            gpu.present(into: texture, signal: event, value: 3) { continuation.resume(returning: $0) }
        }
        #expect(drew)
        let presented = try #require(Self.pixels(of: texture, after: event, value: 3))
        #expect(pixel(presented, width: 128, 11, 15) == pixel(flushed, width: 64, 5, 7), "a whole square of the copy")

        #expect(R.type(of: try send(gpu, R.unref(1), ram: ram)) == 0x1100)
        let gone = [UInt8](try #require(await gpu.read(width: 64, height: 48)).bytes)
        #expect(gone.allSatisfy { $0 == 0 }, "no scanout once the blob went")
        #expect(gpu.counters.rendererErrors == 0)
    }

    // A texture's pixels once the GPU signalled `value`, which a blit copies out; nil when the event does not come.
    static func pixels(of texture: any MTLTexture, after event: any MTLSharedEvent, value: UInt64) -> [UInt8]? {
        let (width, height) = (texture.width, texture.height)
        guard event.wait(untilSignaledValue: value, timeoutMS: 10_000),
            let buffer = texture.device.makeBuffer(length: width * height * 4, options: .storageModeShared),
            let commands = texture.device.makeCommandQueue()?.makeCommandBuffer(),
            let blit = commands.makeBlitCommandEncoder()
        else { return nil }
        blit.copy(
            from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(width: width, height: height, depth: 1), to: buffer, destinationOffset: 0,
            destinationBytesPerRow: width * 4, destinationBytesPerImage: width * height * 4)
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        return [UInt8](UnsafeRawBufferPointer(start: buffer.contents(), count: width * height * 4))
    }

    // Mesa's virgl driver with CONTEXT_INIT: a VIRGL2 context whose ring 0 fences vrend signals as the GPU polls, and
    // blobs of guest memory. vrend gives an OpenGL ES host's guest no host memory, so the OpenGL path maps nothing.
    @Test func runsContextsRingsAndBlobs() throws {
        let folder = try #require(ANGLELibraries.folder)
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil)
        try gpu.start { try VirglRenderer(libraries: folder) }
        defer { gpu.stop() }
        gpu.driverReady(features: .offered)
        gpu.attach(sharedMemory: FakeGPUSharedMemory(size: 1 << 20))
        let ram = TestRAM()
        #expect(gpu.capsets == [1, 2])

        let context = R.contextCreate(1, name: "osmates-rings", contextInit: 2)
        #expect(R.type(of: try send(gpu, context, ram: ram)) == 0x1100)
        let fenced = try send(gpu, R.submit(1, [], fence: 1 << 40, ring: 0), ram: ram)
        #expect(R.type(of: fenced) == 0x1100 && R.fence(of: fenced) == 1 << 40)
        let ring1 = try send(gpu, R.submit(1, [], fence: (1 << 40) + 1, ring: 1), ram: ram)
        #expect(R.type(of: ring1) == 0x1200 && R.fence(of: ring1) == nil, "vrend has ring 0 alone")

        let guest = R.createBlob(3, memory: 1, flags: 1, blob: 0, size: 16384, entries: [(TestRAM.base, 16384)])
        #expect(R.type(of: try send(gpu, guest, ram: ram)) == 0x1100)
        #expect(R.type(of: try send(gpu, R.mapBlob(3, at: 0), ram: ram)) == 0x1205, "guest memory is not mapped")
        #expect(R.type(of: try send(gpu, R.createBlob(4, blob: 99), ram: ram)) == 0x1200, "no host memory 99")
        #expect(R.type(of: try send(gpu, R.unref(3), ram: ram)) == 0x1100)

        let counters = gpu.counters
        #expect(counters.rendererErrors == 2 && counters.lostContexts == 0 && counters.fencesCompleted == 1)
        #expect(counters.mappedBytes == 0 && counters.backingEntries == 0)
    }

    // A Venus context's ring 0 fence comes back from its process through the GPU's polling, with no fence pipe.
    @Test(.enabled(if: VenusBundle.server != nil)) func runsVenusInTheRenderServer() throws {
        let folder = try #require(ANGLELibraries.folder)
        let server = try #require(VenusBundle.server)
        let made = Made()
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil, hostVisible: true)
        try gpu.start {
            let renderer = try VirglRenderer(libraries: folder, renderServer: server)
            made.pid = renderer.renderServerProcess?.pid
            return renderer
        }
        gpu.driverReady(features: .offered)
        gpu.attach(sharedMemory: FakeGPUSharedMemory(size: 1 << 20))
        let ram = TestRAM()
        #expect(gpu.capsets == [1, 2, 4])
        let pid = try #require(made.pid)
        #expect(getpgid(pid) == pid, "a process group of its own")

        let info = try send(gpu, R.request(R.header(0x0108) + R.words(2, 0)), ram: ram)
        let words = (0..<3).map { offset in
            info.withUnsafeBytes {
                UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 24 + offset * 4, as: UInt32.self))
            }
        }
        #expect(words[0] == 4 && words[1] == 0 && words[2] > 0, "\(words)")
        let capset = try send(gpu, R.request(R.header(0x0109) + R.words(4, 0)), ram: ram)
        #expect(R.type(of: capset) == 0x1103 && capset.count == 24 + Int(words[2]))

        let context = R.contextCreate(1, name: "osmates-venus", contextInit: 4)
        #expect(R.type(of: try send(gpu, context, ram: ram)) == 0x1100)
        let fenced = try send(gpu, R.submit(1, [], fence: 1 << 41, ring: 0), ram: ram)
        #expect(R.type(of: fenced) == 0x1100 && R.fence(of: fenced) == 1 << 41)
        #expect(R.type(of: try send(gpu, R.request(R.header(0x0201, context: 1)), ram: ram)) == 0x1100)
        let counters = gpu.counters
        #expect(counters.rendererErrors == 0 && counters.fencesCompleted == 1 && counters.serverContexts == 0)

        gpu.stop()
        #expect(kill(pid, 0) == -1 && errno == ESRCH, "the server is gone")
    }

    // A server that does not start fails virglrenderer's start with Venus, and OpenGL goes on alone.
    @Test func goesOnWithoutVenusWhenTheServerCannotStart() throws {
        let folder = try #require(ANGLELibraries.folder)
        let server = try StandIn.server(script: "exit 0")
        try Data("not a program".utf8).write(to: server.executable)
        let made = Made()
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil, hostVisible: true)
        try gpu.start {
            let renderer = try VirglRenderer(libraries: folder, renderServer: server)
            made.venus = renderer.hasVenus
            made.process = renderer.renderServerProcess
            return renderer
        }
        defer { gpu.stop() }
        gpu.driverReady(features: .offered)
        #expect(gpu.capsets == [1, 2])
        #expect(made.venus == false && made.process == nil)
        let ram = TestRAM()
        #expect(R.type(of: try send(gpu, R.contextCreate(1, contextInit: 2), ram: ram)) == 0x1100)
    }

    // A server that ends after it started takes Venus with it: a Venus context is refused, OpenGL goes on. The renderer
    // starts no server on a GPU without Metal 4.
    @Test(.enabled(if: KosmicKrispFeatureTests.hasMetal4)) func refusesVenusContextsOnceTheServerEnded() throws {
        let folder = try #require(ANGLELibraries.folder)
        let server = try StandIn.server(script: "exit 0")
        let made = Made()
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil, hostVisible: true)
        try gpu.start {
            let renderer = try VirglRenderer(libraries: folder, renderServer: server)
            made.process = renderer.renderServerProcess
            return renderer
        }
        defer { gpu.stop() }
        gpu.driverReady(features: .offered)
        gpu.attach(sharedMemory: FakeGPUSharedMemory(size: 1 << 20))
        let process = try #require(made.process)
        #expect(RenderServerTests.waitUntil { process.hasEnded })
        let ram = TestRAM()
        #expect(gpu.capsets == [1, 2, 4], "the capability sets are the device's from its start")
        #expect(R.type(of: try send(gpu, R.contextCreate(1, contextInit: 4), ram: ram)) == 0x1200)
        #expect(R.type(of: try send(gpu, R.contextCreate(2, contextInit: 2), ram: ram)) == 0x1100)
        #expect(gpu.counters.serverContexts == 0 && gpu.counters.contexts == 1)
    }

    @Test func refusesASecondRendererAndMissingLibraries() throws {
        let folder = try #require(ANGLELibraries.folder)
        #expect(throws: VirglRendererError.self) {
            _ = try VirglRenderer(libraries: FileManager.default.temporaryDirectory.appending(path: "no-angle-here"))
        }
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil)
        try gpu.start { try VirglRenderer(libraries: folder) }
        defer { gpu.stop() }
        let second = VirglGPU(width: 1280, height: 800, edid: nil)
        #expect(throws: GPUStartError.self) { try second.start { try VirglRenderer(libraries: folder) } }
        let ram = TestRAM()
        #expect(R.type(of: try send(gpu, R.contextCreate(1), ram: ram)) == 0x1100, "the first still runs")
        #expect(R.type(of: try send(gpu, R.create3D(1), ram: ram)) == 0x1100)
    }
}

// A context's command stream as Mesa's virgl driver writes it (virgl_protocol.h).
enum VirglStream {
    static func command(_ code: UInt32, _ object: UInt32, _ body: [UInt32]) -> [UInt32] {
        [code | object << 8 | UInt32(body.count) << 16] + body
    }

    static func floats(_ values: Float...) -> [UInt32] {
        values.map(\.bitPattern)
    }

    static func floats(_ values: [Float]) -> [UInt32] {
        values.map(\.bitPattern)
    }

    // TGSI text in whole words, whose length counts its NUL.
    static func shader(_ handle: UInt32, type: UInt32, _ text: String) -> [UInt32] {
        var bytes = Array(text.utf8) + [0]
        let length = UInt32(bytes.count)
        bytes += [UInt8](repeating: 0, count: (4 - bytes.count % 4) % 4)
        let words = stride(from: 0, to: bytes.count, by: 4).map { index in
            bytes[index..<index + 4].reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        }
        return command(1, 4, [handle, type, length, 300, 0] + words)
    }

    // A buffer's first bytes.
    static func inlineWrite(_ resource: UInt32, _ data: [UInt32]) -> [UInt32] {
        command(9, 0, [resource, 0, 0, 0, 0, 0, 0, 0, UInt32(data.count * 4), 1, 1] + data)
    }
}

// What a renderer made on the GPU's thread tells the test.
final class Made: @unchecked Sendable {
    // Written in the start's closure, which `start` waits for, and read after.
    var pid: pid_t?
    var venus: Bool?
    var process: RenderServerProcess?
}

// The render server, the loader and the driver of `make virgl` as the worker's bundle lays them out.
enum VenusBundle {
    static let server: RenderServer? = {
        let frameworks = ANGLELibraries.frameworks
        let bundle = FileManager.default.temporaryDirectory.appending(path: "osmates-venus-\(getpid())")
        let server = RenderServer.inBundle(bundle)
        let files = [
            (frameworks.appending(path: "RenderServer/virgl_render_server"), server.executable),
            (frameworks.appending(path: "RenderServer/kosmickrisp_icd.json"), server.driverManifest),
            (
                frameworks.appending(path: "libvulkan.xcframework/macos-arm64/libvulkan.1.dylib"),
                bundle.appending(path: "Contents/Frameworks/libvulkan.1.dylib")
            ),
            (
                frameworks.appending(path: "libvulkan_kosmickrisp.xcframework/macos-arm64/libvulkan_kosmickrisp.dylib"),
                bundle.appending(path: "Contents/Frameworks/libvulkan_kosmickrisp.dylib")
            ),
        ]
        do {
            for (source, copy) in files where !FileManager.default.fileExists(atPath: copy.path) {
                try FileManager.default.createDirectory(
                    at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: source, to: copy)
            }
            return server.unavailability() == nil ? server : nil
        } catch {
            return nil
        }
    }()
}

// ANGLE's libraries side by side, as a bundle has them: libEGL opens libGLESv2 from its own folder.
enum ANGLELibraries {
    static let frameworks = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "Frameworks")

    static let folder: URL? = {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-angle-\(getpid())")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for name in ["libEGL", "libGLESv2"] {
                let library = frameworks.appending(path: "\(name).xcframework/macos-arm64/\(name).dylib")
                let copy = folder.appending(path: "\(name).dylib")
                if !FileManager.default.fileExists(atPath: copy.path) {
                    try FileManager.default.copyItem(at: library, to: copy)
                }
            }
            return folder
        } catch {
            return nil
        }
    }()
}
