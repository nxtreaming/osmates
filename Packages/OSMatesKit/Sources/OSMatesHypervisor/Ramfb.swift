import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import UniformTypeIdentifiers

// QEMU's ramfb (hw/display/ramfb.c): a framebuffer in guest RAM, which the firmware announces in etc/ramfb.
final class Ramfb: Resettable, Sendable {
    struct Mode: Equatable {
        var address: UInt64
        var width: Int
        var height: Int
        var stride: Int
    }

    static let fileName = "etc/ramfb"
    static let configurationSize = 28
    // DRM_FORMAT_XRGB8888, "XR24": blue, green, red and an unused byte in memory order.
    private static let xrgb8888: UInt32 = 0x3432_5258

    private let memory: GuestMemory
    private let current = Mutex<Mode?>(nil)

    init(memory: GuestMemory) {
        self.memory = memory
    }

    // The firmware sets the display up again after a reset.
    func reset() {
        current.withLock { $0 = nil }
    }

    var mode: Mode? {
        current.withLock { $0 }
    }

    var file: FirmwareConfiguration.File {
        FirmwareConfiguration.File(name: Self.fileName, data: Data(count: Self.configurationSize)) { [self] data in
            configure(data)
        }
    }

    func configure(_ data: Data) {
        guard data.count == Self.configurationSize else { return }
        let fields = stride(from: 8, to: 28, by: 4).map { UInt32(bigEndianBytes: data[$0..<$0 + 4]) }
        let address = UInt64(UInt32(bigEndianBytes: data[0..<4])) << 32 | UInt64(UInt32(bigEndianBytes: data[4..<8]))
        let mode = Mode(address: address, width: Int(fields[2]), height: Int(fields[3]), stride: Int(fields[4]))
        guard fields[0] == Self.xrgb8888, mode.width > 0, mode.height > 0, mode.stride >= mode.width * 4,
            memory.host(mode.address, count: mode.stride * mode.height) != nil
        else { return }
        current.withLock { $0 = mode }
    }

    // A copy of what the framebuffer shows now.
    func image() -> CGImage? {
        guard let mode, let pixels = memory.read(mode.address, count: mode.stride * mode.height),
            let provider = CGDataProvider(data: pixels as CFData)
        else { return nil }
        return CGImage(
            width: mode.width, height: mode.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: mode.stride,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(
                rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    func png() -> (data: Data, width: Int, height: Int)? {
        guard let image = image() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (data as Data, image.width, image.height)
    }
}
