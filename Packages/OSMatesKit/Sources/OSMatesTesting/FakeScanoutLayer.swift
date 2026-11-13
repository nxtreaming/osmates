import Foundation
import Metal
import OSMatesScanout
import Synchronization

// Hands out drawables of its size on a Metal device, or none while a test says, and records which were presented.
public final class FakeScanoutLayer: ScanoutLayer, @unchecked Sendable {
    public final class Drawable: ScanoutDrawable, @unchecked Sendable {
        public let texture: any MTLTexture
        private let presents = Mutex(0)

        init(texture: any MTLTexture) {
            self.texture = texture
        }

        public var presentCount: Int { presents.withLock { $0 } }

        public func present() {
            presents.withLock { $0 += 1 }
        }
    }

    private let device: (any MTLDevice)?
    private let state = Mutex(State())

    private struct State {
        var drawableSize = CGSize.zero
        var withholds = false
        var handed: [Drawable] = []
        var shown: [ScanoutPresentation] = []
    }

    public init(device: (any MTLDevice)?) {
        self.device = device
    }

    public var drawableSize: CGSize {
        get { state.withLock { $0.drawableSize } }
        set { state.withLock { $0.drawableSize = newValue } }
    }

    // No drawable comes in time, as when the window server has none to give.
    public var withholdsDrawables: Bool {
        get { state.withLock { $0.withholds } }
        set { state.withLock { $0.withholds = newValue } }
    }

    // Every drawable handed out, in order.
    public var drawables: [Drawable] { state.withLock { $0.handed } }

    // Every presentation the layer was set to, in order, and the one its drawables have.
    public var presentations: [ScanoutPresentation] { state.withLock { $0.shown } }

    public func show(_ presentation: ScanoutPresentation) {
        state.withLock { $0.shown.append(presentation) }
    }

    public func nextScanoutDrawable() -> (any ScanoutDrawable)? {
        let (size, withholds) = state.withLock { ($0.drawableSize, $0.withholds) }
        guard !withholds, size.width >= 1, size.height >= 1 else { return nil }
        let format = state.withLock { $0.shown.last?.pixelFormat ?? .bgra8Unorm }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format, width: Int(size.width), height: Int(size.height), mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead, .shaderWrite]
        guard let texture = device?.makeTexture(descriptor: descriptor) else { return nil }
        let drawable = Drawable(texture: texture)
        state.withLock { $0.handed.append(drawable) }
        return drawable
    }
}
