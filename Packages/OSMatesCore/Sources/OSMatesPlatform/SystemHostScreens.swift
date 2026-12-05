import AppKit
import ColorSync
import OSMatesApplication
import OSMatesDomain

// The Mac's screens from NSScreen, and their changes from NSApplication.didChangeScreenParametersNotification, in the
// worker, whose main thread runs NSApplication (ADR-0226).
public final class SystemHostScreens: HostScreens {
    private let parameters: ScreenParameterChanges

    public init(center: NotificationCenter = .default) {
        parameters = ScreenParameterChanges(center: center)
    }

    public var changes: AsyncStream<Void> {
        parameters.changes
    }

    @MainActor public var screens: [MacScreen] {
        NSScreen.screens.map(Self.screen(_:))
    }

    @MainActor public var haveSeparateSpaces: Bool {
        NSScreen.screensHaveSeparateSpaces
    }

    // A display's UUID stays as it is unplugged and plugged in again; its display ID may not.
    @MainActor public static func uuid(of screen: NSScreen) -> String? {
        guard let id = screen.cgDirectDisplayID, let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue()
        else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }

    @MainActor static func screen(_ screen: NSScreen) -> MacScreen {
        MacScreen(
            id: uuid(of: screen) ?? screen.localizedName, frame: rect(screen.frame),
            visibleFrame: rect(screen.visibleFrame), safeAreaTop: screen.safeAreaInsets.top,
            scale: Int(screen.backingScaleFactor.rounded()))
    }

    private static func rect(_ rect: NSRect) -> MacRect {
        MacRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)
    }
}
