import Foundation
import Metal
import OSMatesTesting
import OSMatesVirgl
import Testing

@testable import OSMatesGPU

// A 16-bit floating-point scanout, as a guest's HDR desktop is, reaches a drawable of the EDR layer's format with its
// values above 1.0, and a screenshot reads it sRGB-encoded, clipped at 1.0 (ADR-0206). In the renderer's serialized
// suite, as one renderer lives in a process at a time.
extension VirglRendererTests {
    // scRGB values of the test pattern's three columns: 1000 cd/m², SDR white, and half SDR white in linear light.
    static let hdrColumns: [Float] = [12.5, 1.0, 0.5]

    @Test func presentsAHalfFloatScanoutWithItsExtendedRange() async throws {
        let folder = try #require(ANGLELibraries.folder)
        let gpu = VirglGPU(width: 48, height: 16, edid: nil, highDynamicRange: true)
        try gpu.start { try VirglRenderer(libraries: folder) }
        defer { gpu.stop() }
        let ram = TestRAM()
        let (width, height) = (48, 16)
        for y in 0..<height {
            for x in 0..<width {
                let value = Float16(Self.hdrColumns[x / 16])
                for channel in 0..<4 {
                    ram.bytes.storeBytes(
                        of: channel == 3 ? Float16(1) : value, toByteOffset: ((y * width + x) * 4 + channel) * 2,
                        as: Float16.self)
                }
            }
        }
        let size = UInt32(width * height * 8)
        let requests: [GPURequest] = [
            R.create3D(1, format: 94, bind: 1 << 1 | 1 << 3 | 1 << 18, width: UInt32(width), height: UInt32(height)),
            R.attach(1, [(TestRAM.base, size)]),
            R.transfer3D(1, box: [0, 0, 0, UInt32(width), UInt32(height), 1], stride: UInt32(width * 8)),
            R.request(R.header(0x0103) + R.words(0, 0, UInt32(width), UInt32(height), 0, 1)),
        ]
        for request in requests {
            #expect(R.type(of: try send(gpu, request, ram: ram)) == 0x1100)
        }
        #expect(gpu.scanoutFormat == 94 && gpu.highDynamicRange)

        let device = try #require(gpu.metalDevice)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        let event = try #require(device.makeSharedEvent())
        let drew = await withCheckedContinuation { continuation in
            gpu.present(into: texture, signal: event, value: 5) { continuation.resume(returning: $0) }
        }
        #expect(drew, "\(gpu.counters)")
        let presented = try #require(Self.halves(of: texture, after: event, value: 5))
        for (column, value) in Self.hdrColumns.enumerated() {
            let pixel = presented[(8 * width + column * 16 + 8) * 4..<(8 * width + column * 16 + 8) * 4 + 3]
            #expect(pixel.allSatisfy { abs(Float($0) - value) < value / 100 }, "column \(column): \(Array(pixel))")
        }

        // sRGB's encoding of 0.5 is 0.7354, 188 of 255.
        let read = [UInt8](try #require(await gpu.read(width: width, height: height)).bytes)
        func pixel(_ x: Int) -> [UInt8] { Array(read[(8 * width + x) * 4..<(8 * width + x) * 4 + 3]) }
        #expect(pixel(8) == [255, 255, 255] && pixel(24) == [255, 255, 255], "clipped at 1.0")
        #expect(pixel(40).allSatisfy { (187...189).contains($0) }, "\(pixel(40))")
        #expect(gpu.counters.rendererErrors == 0)
    }

    static func halves(of texture: any MTLTexture, after event: any MTLSharedEvent, value: UInt64) -> [Float16]? {
        let (width, height) = (texture.width, texture.height)
        let length = width * height * 8
        guard event.wait(untilSignaledValue: value, timeoutMS: 10_000),
            let buffer = texture.device.makeBuffer(length: length, options: .storageModeShared),
            let commands = texture.device.makeCommandQueue()?.makeCommandBuffer(),
            let blit = commands.makeBlitCommandEncoder()
        else { return nil }
        blit.copy(
            from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(width: width, height: height, depth: 1), to: buffer, destinationOffset: 0,
            destinationBytesPerRow: width * 8, destinationBytesPerImage: length)
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        return [Float16](
            UnsafeBufferPointer(start: buffer.contents().assumingMemoryBound(to: Float16.self), count: length / 2))
    }
}
