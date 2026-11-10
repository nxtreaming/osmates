import CaptureCore
import CoreGraphics
import Foundation

// The guest's one display, as CoreGraphics reads it in the session.
enum Display {
    static var id: CGDirectDisplayID { CGMainDisplayID() }

    // The current mode's pixels, before any fit.
    static func mode() -> Size? {
        guard let mode = CGDisplayCopyDisplayMode(id) else { return nil }
        return Size(width: mode.pixelWidth, height: mode.pixelHeight)
    }

    static func isLocked() -> Bool {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        let windows = (list as? [[String: Any]] ?? []).compactMap { window -> ScreenWindow? in
            guard let owner = window[kCGWindowOwnerName as String] as? String,
                let layer = window[kCGWindowLayer as String] as? Int,
                let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                let frame = CGRect(dictionaryRepresentation: bounds)
            else { return nil }
            return ScreenWindow(owner: owner, layer: layer, frame: frame)
        }
        return isLockScreen(windows, display: CGDisplayBounds(id), shieldingLevel: Int(CGShieldingWindowLevel()))
    }

    // Each reconfiguration of the display, its start and its end, on the main run loop.
    static func watch(_ engine: Engine) {
        let error = CGDisplayRegisterReconfigurationCallback(
            { display, flags, info in
                guard let info, display == Display.id else { return }
                Unmanaged<Engine>.fromOpaque(info).takeUnretainedValue()
                    .reconfigured(began: flags.contains(.beginConfigurationFlag))
            }, Unmanaged.passUnretained(engine).toOpaque())
        if error != .success {
            Engine.logger.error("Cannot watch the display's reconfigurations: \(error.rawValue, privacy: .public)")
        }
    }
}
