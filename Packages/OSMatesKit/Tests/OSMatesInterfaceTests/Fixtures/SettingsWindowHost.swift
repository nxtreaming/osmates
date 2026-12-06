import AppKit
import OSMatesExpectations
import SwiftUI
import Testing

@testable import OSMatesInterface

// Settings' or a machine's Settings window content in a window that never shows, at the windows' shortest size, where a
// chosen result has to scroll into view.
@MainActor
enum SettingsWindowHost {
    static let shortest = CGSize(width: SettingsWindowSize.ideal.width, height: SettingsWindowSize.minimumHeight)

    static func hosted(_ view: some View, _ body: (NSView) async throws -> Void) async throws {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: shortest), styleMask: [.borderless], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
        }
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        try await body(host)
    }

    static func scrolled(_ host: NSView) async throws {
        try await eventually(timeout: .seconds(10)) {
            host.layoutSubtreeIfNeeded()
            return scrollViews(in: host).contains { $0.contentView.bounds.origin.y > 0 }
        }
    }

    static func scrollViews(in view: NSView) -> [NSScrollView] {
        ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap { scrollViews(in: $0) }
    }
}
