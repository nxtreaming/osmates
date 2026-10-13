import AppKit
import ImageIO
import OSMatesDomain
import ScreenCaptureKit
import UniformTypeIdentifiers

// Captures the part of a worker's own window that shows a machine's display, with ScreenCaptureKit (spike S1,
// ADR-0011). A process may capture its own windows without the Screen Recording permission, also while they are
// hidden, minimised or covered.
@MainActor
enum DisplayCapture {
    // With `maxPixelSize`, an image at most that many pixels on its long side, for a thumbnail (ADR-0047).
    static func capture(_ view: NSView, display: DisplaySpec, maxPixelSize: Int? = nil) async throws -> Screenshot {
        let size: (width: Int, height: Int) =
            maxPixelSize.map { MachineThumbnail.fitted(width: display.width, height: display.height, maxPixelSize: $0) }
            ?? (display.width, display.height)
        guard let window = view.window,
            let configuration = configuration(of: view, width: size.width, height: size.height)
        else { throw VirtualizationError.displayUnavailable }
        let content = try await SCShareableContent.currentProcess
        guard let shareable = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
            throw VirtualizationError.captureFailed("the machine's window cannot be captured")
        }
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: shareable),
            configuration: configuration
        )
        return Screenshot(png: try png(image), width: image.width, height: image.height)
    }

    // The view's area of its window at `width` by `height` pixels, for a capture or the display stream, without the
    // window's overlays; nil while the view has no window.
    static func configuration(of view: NSView, width: Int, height: Int) -> SCStreamConfiguration? {
        guard let window = view.window else { return nil }
        let configuration = SCStreamConfiguration()
        // The view's frame in the window, in points from the top-left corner of the window's frame.
        let frame = view.convert(view.bounds, to: nil)
        configuration.sourceRect = CGRect(
            x: frame.minX, y: window.frame.height - frame.maxY, width: frame.width, height: frame.height)
        // One image pixel per guest pixel, whatever the window's size and scale. Without scalesToFit the output
        // only scales down, so a window with fewer pixels than the guest display filled only part of the image.
        configuration.width = width
        configuration.height = height
        configuration.scalesToFit = true
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        // ScreenCaptureKit includes a window's child windows by default, which the overlays are (ADR-0048).
        configuration.includeChildWindows = false
        return configuration
    }

    static func scaled(_ image: CGImage, maxPixelSize: Int) -> CGImage? {
        let size = MachineThumbnail.fitted(width: image.width, height: image.height, maxPixelSize: maxPixelSize)
        guard size.width != image.width || size.height != image.height else { return image }
        guard
            let context = CGContext(
                data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        return context.makeImage()
    }

    static func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw VirtualizationError.captureFailed("cannot encode PNG")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw VirtualizationError.captureFailed("cannot encode PNG")
        }
        return data as Data
    }
}
