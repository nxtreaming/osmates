import AppKit
import Foundation
import Metal
import OSMatesGPU
import OSMatesVirgl
import QuartzCore
import Testing

@testable import OSMatesScanout

// An HDR test pattern for a person to look at: a 16-bit floating-point scanout drawn by the real renderer in a window
// whose layer is in EDR, as a guest's HDR desktop would be (ADR-0206). It runs only with OSMATES_HDR_LOOK set to the
// seconds to show it, as `make hdr-look` sets it, and needs `make virgl`'s libraries.
@MainActor
@Suite(
    .serialized, .timeLimit(.minutes(5)),
    .enabled(
        if: ProcessInfo.processInfo.environment["OSMATES_HDR_LOOK"] != nil,
        "Run make hdr-look, or set OSMATES_HDR_LOOK to the seconds to show the pattern."))
struct ScanoutHDRLookTests {
    static let (width, height) = (1280, 720)

    // scRGB, where 1 is 80 cd/m²: the top half a grey ramp from 0 to 12.5, 1000 cd/m², left to right; below it SDR
    // white, then 2, 4, 8 and 12.5 times it, then red, green and blue at 6.
    static func pattern() -> [Float16] {
        var values = [Float16](repeating: 0, count: width * height * 4)
        let patches: [(Float, Float, Float)] = [
            (1, 1, 1), (2, 2, 2), (4, 4, 4), (8, 8, 8), (12.5, 12.5, 12.5), (6, 0, 0), (0, 6, 0), (0, 0, 6),
        ]
        for y in 0..<height {
            for x in 0..<width {
                let color: (Float, Float, Float)
                if y < height / 2 {
                    let level = 12.5 * Float(x) / Float(width - 1)
                    color = (level, level, level)
                } else {
                    color = patches[x * patches.count / width]
                }
                let index = (y * width + x) * 4
                values[index] = Float16(color.0)
                values[index + 1] = Float16(color.1)
                values[index + 2] = Float16(color.2)
                values[index + 3] = 1
            }
        }
        return values
    }

    @Test func showsAnHDRPatternInEDR() async throws {
        let seconds = Double(ProcessInfo.processInfo.environment["OSMATES_HDR_LOOK"] ?? "") ?? 20
        let folder = try #require(Self.libraries())
        let gpu = VirglGPU(width: Self.width, height: Self.height, edid: nil, highDynamicRange: true)
        try gpu.start { try VirglRenderer(libraries: folder) }
        defer { gpu.stop() }

        let size = Self.width * Self.height * 8
        let memory = Memory(size: size)
        Self.pattern().withUnsafeBytes { memory.bytes.copyMemory(from: $0.baseAddress!, byteCount: size) }
        let base: UInt64 = 0x4000_0000
        let (width, height) = (UInt32(Self.width), UInt32(Self.height))
        let requests: [(GPURequest, [GPUMemoryRegion]?)] = [
            (try Self.request(0x0204, [1, 2, 94, 1 << 1 | 1 << 3 | 1 << 18, width, height, 1, 1, 0, 0, 0, 0]), nil),
            (
                try Self.request(0x0106, [1, 1], extra: Self.bytes(base) + Self.bytes(UInt32(size), 0)),
                [GPUMemoryRegion(bytes: memory.bytes, length: size, owner: memory)]
            ),
            (
                try Self.request(
                    0x0205, [],
                    extra: [0, 0, 0, width, height, 1].flatMap { Self.bytes($0) } + Self.bytes(UInt64(0))
                        + Self.bytes(1, 0, width * 8, 0)), nil
            ),
            (try Self.request(0x0103, [0, 0, width, height, 0, 1]), nil),
        ]
        for (request, backing) in requests {
            let reply = await withCheckedContinuation { continuation in
                gpu.execute(request, on: .control, backing: backing) { continuation.resume(returning: $0) }
            }
            #expect(reply.prefix(4) == Data([0x00, 0x11, 0x00, 0x00]), "\(request.command)")
        }

        NSApplication.shared.setActivationPolicy(.regular)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: Self.width / 2, height: Self.height / 2),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "HDR test pattern"
        let view = ScanoutView(source: gpu, refreshesItself: false)
        defer { view.stop() }
        window.contentView = view
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate()
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            view.presenter.tick()
            try await Task.sleep(for: .milliseconds(16))
        }
        let headroom = window.screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1
        print("The window's screen shows EDR values up to \(headroom).")
        #expect(view.presenter.presented > 0)
        #expect(view.metalLayer.pixelFormat == .rgba16Float && view.metalLayer.wantsExtendedDynamicRangeContent)
        window.close()
    }

    final class Memory: @unchecked Sendable {
        let bytes: UnsafeMutableRawPointer

        init(size: Int) {
            bytes = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
        }

        deinit {
            bytes.deallocate()
        }
    }

    // A control request: its header, then `words` and `extra` (VIRTIO 1.3, 5.7.6.7).
    static func request(_ type: UInt32, _ words: [UInt32], extra: [UInt8] = []) throws -> GPURequest {
        try GPURequest(Data(bytes(type, 0, 0, 0, 0, 0) + words.flatMap { bytes($0) } + extra))
    }

    static func bytes(_ values: UInt32...) -> [UInt8] {
        values.flatMap { withUnsafeBytes(of: $0.littleEndian, Array.init) }
    }

    static func bytes(_ value: UInt64) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian, Array.init)
    }

    static func libraries() -> URL? {
        let frameworks = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Frameworks")
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-angle-\(getpid())")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for name in ["libEGL", "libGLESv2"] {
                let copy = folder.appending(path: "\(name).dylib")
                if !FileManager.default.fileExists(atPath: copy.path) {
                    try FileManager.default.copyItem(
                        at: frameworks.appending(path: "\(name).xcframework/macos-arm64/\(name).dylib"), to: copy)
                }
            }
            return folder
        } catch {
            return nil
        }
    }
}
