import CoreGraphics
import Foundation
import Synchronization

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
    // Told when the guest sets a mode, which it does before it draws.
    private let observer = Mutex<(@Sendable () -> Void)?>(nil)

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

    func onConfigure(_ handler: @escaping @Sendable () -> Void) {
        observer.withLock { $0 = handler }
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
        observer.withLock { $0 }?()
    }

    // A value that changes when the framebuffer's contents do, from a sample of its pixels.
    func signature() -> UInt64? {
        guard let mode, let pixels = memory.host(mode.address, count: mode.stride * mode.height) else { return nil }
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for offset in stride(from: 0, to: mode.stride * mode.height - 8, by: 1021) {
            hash = (hash ^ pixels.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) &* 0x0000_0100_0000_01B3
        }
        return hash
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
}
