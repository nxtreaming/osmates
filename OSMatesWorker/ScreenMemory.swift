import AppKit
import ColorSync

// The screen a display's window was last on, by the screen's UUID, which stays as a screen is unplugged and plugged in
// again, with the window's place on it: a frame autosave alone prefers the active screen (ADR-0226).
@MainActor
struct ScreenMemory {
    let key: String

    static func uuid(of screen: NSScreen) -> String? {
        guard let id = screen.cgDirectDisplayID, let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue()
        else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }

    static var screens: Set<String> {
        Set(NSScreen.screens.compactMap(uuid(of:)))
    }

    // The top left corner's place from the screen's visible top left.
    func save(_ window: NSWindow) {
        guard let screen = window.screen, let uuid = Self.uuid(of: screen) else { return }
        let visible = screen.visibleFrame
        UserDefaults.standard.set(
            ["screen": uuid, "x": window.frame.minX - visible.minX, "y": window.frame.maxY - visible.maxY],
            forKey: key)
    }

    // On the remembered screen when it is there and the window is on another, within its visible frame.
    func restore(_ window: NSWindow) {
        guard let saved = UserDefaults.standard.dictionary(forKey: key), let uuid = saved["screen"] as? String,
            let x = saved["x"] as? Double, let y = saved["y"] as? Double,
            let screen = NSScreen.screens.first(where: { Self.uuid(of: $0) == uuid }),
            window.screen.flatMap(Self.uuid(of:)) != uuid
        else { return }
        let visible = screen.visibleFrame
        let size = window.frame.size
        let left = min(max(visible.minX + x, visible.minX), max(visible.minX, visible.maxX - size.width))
        let top = min(max(visible.maxY + y, visible.minY + size.height), visible.maxY)
        window.setFrameOrigin(NSPoint(x: left, y: top - size.height))
    }
}
