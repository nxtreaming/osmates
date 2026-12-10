import AppKit

// A Windows app's own Mac app: its Dock tile, menu bar and windows, for one app of one machine (ADR-0249 point 12).
@main
enum LauncherApp {
    static func main() {
        let application = NSApplication.shared
        let delegate = LauncherAppDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) {
            application.run()
        }
    }
}
