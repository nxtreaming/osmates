import AppKit
import OSLog

// Opens an `osmates` link in one copy of OSMates.app, never in another copy that registered the same scheme: the
// workers' menus, the notifications, the menu bar extra and the Agents window (ADR-0079, ADR-0111).
public enum AppLinkOpener {
    @MainActor
    public static func open(_ url: URL, in app: URL) {
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) {
            _, error in
            if let error {
                Logger(subsystem: "com.osmates.OSMates", category: "links").error(
                    "OSMates did not open \(url, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // Throws what macOS answered instead of logging it, for a caller that reports it: `osmates account sign-in`.
    @MainActor
    public static func opening(_ url: URL, in app: URL) async throws {
        _ = try await NSWorkspace.shared.open(
            [url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }
}
