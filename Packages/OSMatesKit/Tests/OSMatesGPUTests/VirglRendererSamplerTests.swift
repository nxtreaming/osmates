import Foundation
import OSMatesTesting
import OSMatesVirgl
import Testing

@testable import OSMatesGPU

// ANGLE on Metal is OpenGL ES 3.0 with GL_EXT_texture_mirror_clamp_to_edge and no texture border clamp.
extension VirglRendererTests {
    @Test func keepsContextsThatMakeAnySamplerState() throws {
        let folder = try #require(ANGLELibraries.folder)
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil)
        try gpu.start { try VirglRenderer(libraries: folder) }
        defer { gpu.stop() }
        let ram = TestRAM()
        typealias S = VirglStream
        typealias Sampler = VirglStream.Sampler

        var cases: [(name: String, sampler: Sampler)] = (0..<8).map { ("wrap\($0)", Sampler(wrap: $0)) }
        for min: UInt32 in 0...1 {
            for mip: UInt32 in 0...2 {
                for mag: UInt32 in 0...1 {
                    cases.append(("filter\(min)\(mip)\(mag)", Sampler(minFilter: min, mipFilter: mip, magFilter: mag)))
                }
            }
        }
        cases += (0..<8).map { ("compare\($0)", Sampler(compareMode: 1, compareFunc: $0)) }
        cases += [
            ("seamless", Sampler(seamless: 1)),
            ("anisotropy", Sampler(minFilter: 1, mipFilter: 1, magFilter: 1, anisotropy: 16)),
            ("lodbias", Sampler(lodBias: 2.5)),
            ("lods", Sampler(mipFilter: 1, minLod: 0.5, maxLod: 4)),
            ("borderfloat", Sampler(wrap: 3, border: S.floats(1, 0.5, 0, 1))),
            ("borderint", Sampler(wrap: 3, border: [1, 2, 3, 4])),
            ("mixed", Sampler(wrapS: 3, wrapT: 2, wrapR: 0)),
        ]

        // vrend looks at a context's error as it switches to it, so a stream for another context goes in between.
        let other: UInt32 = 100
        #expect(R.type(of: try send(gpu, R.contextCreate(other), ram: ram)) == 0x1100)
        var ended: [String] = []
        for (index, entry) in cases.enumerated() {
            let context = UInt32(index + 1)
            #expect(R.type(of: try send(gpu, R.contextCreate(context, name: entry.name), ram: ram)) == 0x1100)
            let made = R.type(of: try send(gpu, R.submit(context, entry.sampler.create(1)), ram: ram))
            #expect(R.type(of: try send(gpu, R.submit(other, S.command(0, 0, [])), ram: ram)) == 0x1100)
            let bound = R.type(of: try send(gpu, R.submit(context, S.command(18, 0, [1, 0, 1])), ram: ram))
            if made != 0x1100 || bound != 0x1100 {
                ended.append(entry.name)
            }
            #expect(R.type(of: try send(gpu, R.request(R.header(0x0201, context: context)), ram: ram)) == 0x1100)
        }
        #expect(ended.isEmpty, "the sampler states that ended their context: \(ended)")
        #expect(gpu.counters.lostContexts == 0 && gpu.counters.rendererErrors == 0)
    }

    // 12 pixels at u from -1 to 2 over a red and green 2 by 1 texture, per wrap mode.
    @Test func drawsWithEveryWrapModeTheGuestSends() throws {
        let folder = try #require(ANGLELibraries.folder)
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil)
        try gpu.start { try VirglRenderer(libraries: folder) }
        defer { gpu.stop() }
        let ram = TestRAM()
        typealias S = VirglStream

        let resources = [
            R.create3D(8, bind: 1 << 1 | 1 << 3, width: 12, height: 1),
            R.create3D(9, bind: 1 << 3, width: 2, height: 1),
            R.create3D(10, target: 0, format: 64, bind: 1 << 4, width: 48, height: 1),
            R.create3D(11, format: 10, bind: 1 << 3, width: 2, height: 1),
            R.create3D(12, format: 9, bind: 1 << 3, width: 2, height: 1),
            R.create3D(13, format: 20, bind: 1 << 0 | 1 << 3, width: 2, height: 1),
        ]
        for resource in resources {
            #expect(R.type(of: try send(gpu, resource, ram: ram)) == 0x1100)
        }

        let vertex = """
            VERT
            DCL IN[0]
            DCL OUT[0], POSITION
            DCL OUT[1], GENERIC[0]
            DCL TEMP[0]
            IMM[0] FLT32 {    0.0000,     1.0000,     0.0000,     0.0000}
            MOV TEMP[0].xy, IN[0].xyxx
            MOV TEMP[0].zw, IMM[0].xxxy
            MOV OUT[0], TEMP[0]
            MOV TEMP[0].xy, IN[0].zwxx
            MOV OUT[1], TEMP[0]
            END
            """
        let fragment = """
            FRAG
            DCL IN[0], GENERIC[0], PERSPECTIVE
            DCL OUT[0], COLOR
            DCL SAMP[0]
            DCL SVIEW[0], 2D, FLOAT
            DCL TEMP[0]
            TEX TEMP[0], IN[0], SAMP[0], 2D
            MOV OUT[0], TEMP[0]
            END
            """
        // One triangle over the target; u is -1 at its left edge and 2 at its right.
        let triangle = S.floats(-1, -1, -1, 0.5, 3, -1, 5, 0.5, -1, 3, -1, 0.5)
        func draw(_ context: UInt32, view resource: UInt32, format: UInt32, sampler: VirglStream.Sampler) throws
            -> UInt32
        {
            #expect(R.type(of: try send(gpu, R.contextCreate(context, name: "sampler\(context)"), ram: ram)) == 0x1100)
            for id: UInt32 in [8, 9, 10, 11, 12, 13] {
                let attach = R.request(R.header(0x0202, context: context) + R.words(id, 0))
                #expect(R.type(of: try send(gpu, attach, ram: ram)) == 0x1100)
            }
            var stream = S.command(1, 8, [1, 8, 1, 0, 0])
            stream += S.command(1, 1, [2, 0, 0, 0xF << 27] + [UInt32](repeating: 0, count: 7))
            stream += S.command(1, 3, [3, 0, 0, 0, 0])
            stream += S.command(1, 2, [4, 1 << 1 | 1 << 29] + S.floats(1) + [0, 0] + S.floats(1) + [0, 0, 0])
            stream += S.command(1, 5, [5, 0, 0, 0, 31])
            stream += S.shader(6, type: 0, vertex) + S.shader(7, type: 1, fragment)
            stream += S.command(2, 1, [2]) + S.command(2, 3, [3]) + S.command(2, 2, [4]) + S.command(2, 5, [5])
            stream += S.command(31, 0, [6, 0]) + S.command(31, 0, [7, 1])
            stream += S.command(5, 0, [1, 0, 1])
            stream += S.command(4, 0, [0] + S.floats(6, 0.5, 0.5, 6, 0.5, 0.5))
            stream += S.inlineWrite(10, triangle)
            stream += S.command(9, 0, [9, 0, 0, 8, 0, 0, 0, 0, 2, 1, 1, 0xFFFF_0000, 0xFF00_FF00])
            stream += S.command(6, 0, [16, 0, 10])
            stream += S.command(1, 6, [9, resource, format, 0, 0, 0 | 1 << 3 | 2 << 6 | 3 << 9])
            stream += S.command(10, 0, [1, 0, 9])
            stream += sampler.create(10) + S.command(18, 0, [1, 0, 10])
            stream += S.command(7, 0, [1 << 2] + S.floats(0, 0, 1, 1) + [0, 0, 0])
            stream += S.command(8, 0, [0, 3, 4, 0, 1, 0, 0, 0, 0, 0, 2, 0])
            return R.type(of: try send(gpu, R.submit(context, stream, fence: UInt64(context)), ram: ram))
        }
        func read() throws -> String {
            #expect(R.type(of: try send(gpu, R.attach(8, [(TestRAM.base, 12 * 4)]), ram: ram)) == 0x1100)
            let back = R.transfer3D(8, box: [0, 0, 0, 12, 1, 1], stride: 12 * 4, toHost: false)
            #expect(R.type(of: try send(gpu, back, ram: ram)) == 0x1100)
            let pixels = Array(UnsafeRawBufferPointer(start: ram.bytes, count: 12 * 4))
            #expect(R.type(of: try send(gpu, R.request(R.header(0x0107) + R.words(8, 0)), ram: ram)) == 0x1100)
            return String(
                (0..<12).map { x -> Character in
                    let (blue, green, red) = (pixels[x * 4], pixels[x * 4 + 1], pixels[x * 4 + 2])
                    return red > 200 && green < 50 && blue < 50 ? "r" : green > 200 && red < 50 && blue < 50 ? "g" : "?"
                })
        }

        let edge = "rrrrrrgggggg"
        let mirrorOnce = "ggrrrrgggggg"
        // On ANGLE: CLAMP and CLAMP_TO_BORDER sample as edge, the mirror clamp modes as mirror once.
        let expected = ["rrggrrggrrgg", edge, edge, edge, "ggrrrrggggrr", mirrorOnce, mirrorOnce, mirrorOnce]
        var drawn: [String] = []
        for wrap: UInt32 in 0..<8 {
            let context = wrap + 1
            let submitted = try draw(context, view: 9, format: 1, sampler: .init(wrap: wrap))
            drawn.append(submitted == 0x1100 ? try read() : "ended")
            #expect(R.type(of: try send(gpu, R.request(R.header(0x0201, context: context)), ram: ram)) == 0x1100)
        }
        #expect(drawn == expected, "wrap modes 0 to 7 drew \(drawn)")

        // A8 is R8 with a swizzle, whose border vrend moves to red; S8Z24 is a depth and stencil view.
        let views: [(resource: UInt32, format: UInt32)] = [(11, 10), (12, 9), (13, 20)]
        var ended: [UInt32] = []
        for (index, view) in views.enumerated() {
            let context = UInt32(20 + index)
            let sampler = VirglStream.Sampler(wrap: 3, border: S.floats(0.25, 0.5, 0.75, 1))
            if try draw(context, view: view.resource, format: view.format, sampler: sampler) != 0x1100 {
                ended.append(view.format)
            }
            let next = R.submit(context, S.command(7, 0, [1 << 2] + S.floats(0, 0, 0, 1) + [0, 0, 0]))
            if R.type(of: try send(gpu, next, ram: ram)) != 0x1100, !ended.contains(view.format) {
                ended.append(view.format)
            }
            #expect(R.type(of: try send(gpu, R.request(R.header(0x0201, context: context)), ram: ram)) == 0x1100)
        }
        #expect(ended.isEmpty, "views in formats \(ended) ended their context")
        #expect(gpu.counters.lostContexts == 0 && gpu.counters.rendererErrors == 0)
    }
}

extension VirglStream {
    // A sampler state as Mesa's virgl driver encodes it: S0's fields, the LOD bias and range, and the border.
    struct Sampler {
        var wrapS: UInt32 = 0
        var wrapT: UInt32 = 0
        var wrapR: UInt32 = 0
        var minFilter: UInt32 = 0
        // NEAREST 0, LINEAR 1, NONE 2.
        var mipFilter: UInt32 = 2
        var magFilter: UInt32 = 0
        var compareMode: UInt32 = 0
        var compareFunc: UInt32 = 0
        var seamless: UInt32 = 0
        var anisotropy: UInt32 = 0
        var lodBias: Float = 0
        var minLod: Float = 0
        var maxLod: Float = 1000
        var border: [UInt32] = [0, 0, 0, 0]

        init(
            wrap: UInt32 = 0, minFilter: UInt32 = 0, mipFilter: UInt32 = 2, magFilter: UInt32 = 0,
            compareMode: UInt32 = 0, compareFunc: UInt32 = 0, seamless: UInt32 = 0, anisotropy: UInt32 = 0,
            lodBias: Float = 0, minLod: Float = 0, maxLod: Float = 1000, border: [UInt32] = [0, 0, 0, 0]
        ) {
            (wrapS, wrapT, wrapR) = (wrap, wrap, wrap)
            (self.minFilter, self.mipFilter, self.magFilter) = (minFilter, mipFilter, magFilter)
            (self.compareMode, self.compareFunc, self.seamless, self.anisotropy) =
                (compareMode, compareFunc, seamless, anisotropy)
            (self.lodBias, self.minLod, self.maxLod, self.border) = (lodBias, minLod, maxLod, border)
        }

        init(wrapS: UInt32, wrapT: UInt32, wrapR: UInt32) {
            self.init()
            (self.wrapS, self.wrapT, self.wrapR) = (wrapS, wrapT, wrapR)
        }

        var s0: UInt32 {
            wrapS | wrapT << 3 | wrapR << 6 | minFilter << 9 | mipFilter << 11 | magFilter << 13 | compareMode << 15
                | compareFunc << 16 | seamless << 19 | anisotropy << 20
        }

        func create(_ handle: UInt32) -> [UInt32] {
            VirglStream.command(1, 7, [handle, s0] + VirglStream.floats(lodBias, minLod, maxLod) + border)
        }
    }
}
