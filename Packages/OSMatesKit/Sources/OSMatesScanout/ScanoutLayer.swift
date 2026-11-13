import AppKit
import Metal
import QuartzCore

// What a presenter draws on: a `CAMetalLayer`, or a test's own.
public protocol ScanoutLayer: AnyObject {
    // In pixels.
    var drawableSize: CGSize { get }
    // Nil when none came in time.
    func nextScanoutDrawable() -> (any ScanoutDrawable)?
    // The pixel format, colour space and EDR the next drawables have (ADR-0206).
    func show(_ presentation: ScanoutPresentation)
}

// A texture the renderer draws into, which shows once presented.
public protocol ScanoutDrawable {
    var texture: any MTLTexture { get }
    func present()
}

extension CAMetalLayer: ScanoutLayer {
    public func nextScanoutDrawable() -> (any ScanoutDrawable)? {
        nextDrawable().map(MetalDrawable.init)
    }

    // The layer a scanout is drawn on: B8G8R8A8 in sRGB, opaque, black until the first frame.
    public static func scanout(on device: (any MTLDevice)?) -> CAMetalLayer {
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        // The renderer draws into the texture through OpenGL ES, which may blit as well as render.
        layer.framebufferOnly = false
        layer.isOpaque = true
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.backgroundColor = NSColor.black.cgColor
        layer.allowsNextDrawableTimeout = true
        return layer
    }
}

struct MetalDrawable: ScanoutDrawable {
    let drawable: any CAMetalDrawable

    var texture: any MTLTexture { drawable.texture }

    func present() {
        drawable.present()
    }
}
