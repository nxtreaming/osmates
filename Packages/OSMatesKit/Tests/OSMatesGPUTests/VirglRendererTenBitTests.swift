import Foundation
import Metal
import OSMatesTesting
import OSMatesVirgl
import Testing

@testable import OSMatesGPU

// A Windows 3D driver's 10-bit mode scans out an R10G10B10A2 blob: its copy reaches a drawable of the layer's 10-bit
// format with every bit, and a screenshot reads it at 8 bits. In the renderer's serialized suite, as one renderer lives
// in a process at a time.
extension VirglRendererTests {
    // Red follows x, green y and blue falls with x, each over most of its 10 bits; alpha is 3.
    static func tenBitWord(_ x: Int, _ y: Int) -> UInt32 {
        UInt32(x * 16) | UInt32(y * 21) << 10 | UInt32(1023 - x * 16) << 20 | 3 << 30
    }

    @Test func presentsA10BitBlobWithEveryBit() async throws {
        let folder = try #require(ANGLELibraries.folder)
        let (width, height) = (64, 48)
        let gpu = VirglGPU(width: width, height: height, edid: nil)
        try gpu.start { try VirglRenderer(libraries: folder) }
        defer { gpu.stop() }
        gpu.driverReady(features: .offered)
        let ram = TestRAM()
        for y in 0..<height {
            for x in 0..<width {
                ram.bytes.storeBytes(
                    of: Self.tenBitWord(x, y).littleEndian, toByteOffset: (y * width + x) * 4, as: UInt32.self)
            }
        }
        // BLOB_ALIGNMENT's 16 KiB holds the 12 KiB framebuffer.
        let blob = R.createBlob(
            1, memory: 1, flags: 0, blob: 0, size: 16384, entries: [(TestRAM.base, 16384)], context: 0)
        #expect(R.type(of: try send(gpu, blob, ram: ram)) == 0x1100)
        let scanout = R.request(
            R.header(0x010D) + R.words(0, 0, UInt32(width), UInt32(height), 0, 1, UInt32(width), UInt32(height), 8, 0)
                + R.words(UInt32(width * 4), 0, 0, 0) + R.words(0, 0, 0, 0))
        #expect(R.type(of: try send(gpu, scanout, ram: ram)) == 0x1100)
        #expect(gpu.scanoutFormat == 8)

        let device = try #require(gpu.metalDevice)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgb10a2Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        let event = try #require(device.makeSharedEvent())
        let drew = await withCheckedContinuation { continuation in
            gpu.present(into: texture, signal: event, value: 7) { continuation.resume(returning: $0) }
        }
        #expect(drew, "\(gpu.counters)")
        let presented = try #require(Self.pixels(of: texture, after: event, value: 7))
        func word(_ x: Int, _ y: Int) -> UInt32 {
            presented.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: (y * width + x) * 4, as: UInt32.self) }
        }
        for (x, y) in [(0, 0), (63, 0), (0, 47), (63, 47), (17, 29), (40, 3)] {
            #expect(word(x, y) & 0x3FFF_FFFF == Self.tenBitWord(x, y) & 0x3FFF_FFFF, "(\(x), \(y))")
        }

        // B8G8R8A8 rows from the top, each channel the nearest of 255 steps.
        let read = [UInt8](try #require(await gpu.read(width: width, height: height)).bytes)
        for (x, y) in [(0, 0), (63, 47), (17, 29)] {
            let source = Self.tenBitWord(x, y)
            let channels = [source >> 20, source >> 10, source].map { Double($0 & 1023) * 255 / 1023 }
            let offset = (y * width + x) * 4
            for (index, value) in channels.enumerated() {
                #expect(abs(Double(read[offset + index]) - value) <= 1, "(\(x), \(y)) channel \(index)")
            }
        }
        #expect(gpu.counters.rendererErrors == 0)
    }
}
