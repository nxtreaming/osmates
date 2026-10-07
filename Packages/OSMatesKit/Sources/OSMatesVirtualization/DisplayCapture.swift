import AppKit
import ImageIO
import OSMatesDomain
import ScreenCaptureKit
import UniformTypeIdentifiers

/// Captures the part of a worker's own window that shows a machine's display, with ScreenCaptureKit (spike S1,
/// ADR-0011). A process may capture its own windows without the Screen Recording permission, also while they are
/// hidden, minimised or covered.
@MainActor
enum DisplayCapture {
    static func capture(_ view: NSView, display: DisplaySpec) async throws -> Screenshot {
        guard let window = view.window else { throw VirtualizationError.displayUnavailable }
        let content = try await SCShareableContent.currentProcess
        guard let shareable = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
            throw VirtualizationError.captureFailed("the machine's window cannot be captured")
        }
        let configuration = SCStreamConfiguration()
        // The view's frame in the window, in points from the top-left corner of the window's frame.
        let frame = view.convert(view.bounds, to: nil)
        configuration.sourceRect = CGRect(
            x: frame.minX, y: window.frame.height - frame.maxY, width: frame.width, height: frame.height)
        // One image pixel per guest pixel, whatever the window's size and scale. Without scalesToFit the output
        // only scales down, so a window with fewer pixels than the guest display filled only part of the image.
        configuration.width = display.width
        configuration.height = display.height
        configuration.scalesToFit = true
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: shareable),
            configuration: configuration
        )
        return Screenshot(png: try png(image), width: image.width, height: image.height)
    }

    private static func png(_ image: CGImage) throws -> Data {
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
