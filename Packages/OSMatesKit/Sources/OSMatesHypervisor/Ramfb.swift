import CoreGraphics
import Foundation
import Synchronization

// QEMU's ramfb (hw/display/ramfb.c): a framebuffer in guest RAM, which the firmware announces in etc/ramfb.
final class Ramfb: Resettable, Sendable {
    struct Mode: Codable, Equatable, Sendable {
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
    private let observer = Mutex<Callback?>(nil)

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

    // The mode the firmware set, checked as its configuration is (ADR-0064).
    func restore(_ mode: Mode?) throws {
        if let mode, !holds(mode) {
            throw DeviceState.invalid("the ramfb", "has a mode outside memory")
        }
        current.withLock { $0 = mode }
    }

    // Stride and height are bounded before their product, which then cannot overflow.
    private func holds(_ mode: Mode) -> Bool {
        mode.width > 0 && mode.height > 0 && mode.stride <= 1 << 16 && mode.width <= mode.stride / 4
            && mode.height <= 1 << 14 && memory.host(mode.address, count: mode.stride * mode.height) != nil
    }

    func onConfigure(_ handler: @escaping @Sendable () -> Void) {
        observer.withLock { $0 = Callback(run: handler) }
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
        guard fields[0] == Self.xrgb8888, holds(mode) else { return }
        current.withLock { $0 = mode }
        observer.withLock { $0 }?.run()
    }

    // The framebuffer's pixels as they are in guest memory now, while `body` runs.
    func withPixels<Value>(_ body: (UnsafeRawBufferPointer) -> Value) -> Value? {
        guard let mode, let pixels = memory.host(mode.address, count: mode.stride * mode.height) else { return nil }
        return body(UnsafeRawBufferPointer(start: pixels, count: mode.stride * mode.height))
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
