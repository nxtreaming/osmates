import AppKit
import SwiftUI

// A view drawn as a window's content shows it, in a window that is never ordered on screen: no screen, no input and no
// Screen Recording permission. The process is never the active app, so controls draw as in a window behind another
// app's. Only the content view draws: a title bar, a toolbar, menus and a sheet's presentation are the window's frame
// and the window server's, which AppKit documents no way to draw. With OSMATES_SCREENSHOTS naming a folder, as
// `make screenshots` sets it, each shot is written there as `<surface>-<state>-<light|dark>[-small].png`, in US English
// whatever the Mac's region, so that numbers draw alike on every Mac; without it the views are drawn and nothing is
// written. OSMATES_PSEUDOLANGUAGE `double` draws every localized string at twice its length, as Foundation's
// NSDoubleLocalizedStrings does; `make screenshots` draws `accented` from a catalog copy of its own, since Foundation's
// NSAccentuateLocalizedStrings accents the letters of %lld and then reads a number as an object.
@MainActor
public struct Screenshots {
    public enum Appearance: String, CaseIterable, Sendable {
        case light, dark

        public var name: NSAppearance.Name {
            switch self {
            case .light: .aqua
            case .dark: .darkAqua
            }
        }
    }

    public struct Shot: Sendable {
        public var name: String
        public var png: Data
        public var pixelWidth: Int
        public var pixelHeight: Int
        // The window was visible, or listed among the windows on screen, while it drew.
        public var windowWasShown: Bool
        public var file: URL?
    }

    public enum Failure: Error, CustomStringConvertible {
        case noBitmap(CGSize)
        case noPNG

        public var description: String {
            switch self {
            case .noBitmap(let size): "No bitmap of \(size.width) x \(size.height) points"
            case .noPNG: "The bitmap gave no PNG"
            }
        }
    }

    public let folder: URL?
    // A package test has no bundle; `make screenshots` names the build's, whose icon the system draws.
    public let appIcon: NSImage

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        folder = environment["OSMATES_SCREENSHOTS"].flatMap { $0.isEmpty ? nil : URL(filePath: $0) }
        appIcon =
            environment["OSMATES_SCREENSHOT_APP"].flatMap { path in
                FileManager.default.fileExists(atPath: path) ? NSWorkspace.shared.icon(forFile: path) : nil
            } ?? NSWorkspace.shared.icon(for: .applicationBundle)
        if folder != nil {
            Self.setLanguage(pseudolanguage: environment["OSMATES_PSEUDOLANGUAGE"])
        }
    }

    // In the argument domain, as `-AppleLocale en_US` on the command line would put them. Foundation reads each once,
    // at the process's first locale or localized string, which in `make screenshots` comes after the first suite made
    // this harness: every suite makes it before its tests draw.
    static func setLanguage(pseudolanguage: String?) {
        var domain = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        domain["AppleLocale"] = "en_US"
        domain["AppleLanguages"] = ["en-US"]
        if pseudolanguage == "double" {
            domain["NSDoubleLocalizedStrings"] = true
        }
        UserDefaults.standard.setVolatileDomain(domain, forName: UserDefaults.argumentDomain)
    }

    // In light and dark, at `size` in points; `small` marks the smallest size a surface takes.
    @discardableResult
    public func shoot(
        _ view: some View, surface: String, state: String, size: CGSize, small: Bool = false
    ) async throws -> [Shot] {
        var shots: [Shot] = []
        for appearance in Appearance.allCases {
            let name = Self.name(surface: surface, state: state, appearance: appearance, small: small)
            var shot = try await Self.render(view, size: size, appearance: appearance, name: name)
            shot.file = try write(shot)
            shots.append(shot)
        }
        return shots
    }

    @discardableResult
    public func shoot(
        _ view: @escaping @MainActor () -> NSView, surface: String, state: String, size: CGSize, small: Bool = false
    ) async throws -> [Shot] {
        var shots: [Shot] = []
        for appearance in Appearance.allCases {
            let name = Self.name(surface: surface, state: state, appearance: appearance, small: small)
            var shot = try await Self.render(view(), size: size, appearance: appearance, name: name)
            shot.file = try write(shot)
            shots.append(shot)
        }
        return shots
    }

    public static func render(
        _ view: some View, size: CGSize, appearance: Appearance, name: String = "view"
    ) async throws -> Shot {
        try await render(NSHostingView(rootView: view), size: size, appearance: appearance, name: name)
    }

    public static func render(
        _ view: NSView, size: CGSize, appearance: Appearance, name: String = "view"
    ) async throws -> Shot {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance.name)
        defer { window.close() }
        let content = Backdrop(frame: NSRect(origin: .zero, size: size))
        view.frame = content.bounds
        view.autoresizingMask = [.width, .height]
        content.addSubview(view)
        window.contentView = content
        for _ in 0..<3 {
            settle(content)
            await Task.yield()
        }
        window.displayIfNeeded()
        let (png, pixels) = try png(of: content)
        let shown = window.isVisible || isOnScreen(window)
        return Shot(name: name, png: png, pixelWidth: pixels.width, pixelHeight: pixels.height, windowWasShown: shown)
    }

    static func name(surface: String, state: String, appearance: Appearance, small: Bool) -> String {
        let parts: [String?] = [surface, state, appearance.rawValue, small ? "small" : nil]
        return parts.compactMap(\.self).joined(separator: "-")
    }

    // SwiftUI lays out and draws on the main run loop's next turns.
    private static func settle(_ view: NSView) {
        view.layoutSubtreeIfNeeded()
        CFRunLoopRunInMode(.defaultMode, 0.02, false)
    }

    // Twice the view's points: a window on no screen has a 1x backing.
    private static func png(of view: NSView) throws -> (Data, (width: Int, height: Int)) {
        let bounds = view.bounds
        guard
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * 2), pixelsHigh: Int(bounds.height * 2),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0)
        else { throw Failure.noBitmap(bounds.size) }
        rep.size = bounds.size
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            view.cacheDisplay(in: bounds, to: rep)
        }
        guard let png = rep.representation(using: .png, properties: [:]) else { throw Failure.noPNG }
        return (png, (rep.pixelsWide, rep.pixelsHigh))
    }

    // The window server's list of on-screen windows gives numbers without Screen Recording permission.
    private static func isOnScreen(_ window: NSWindow) -> Bool {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.contains { ($0[kCGWindowNumber as String] as? Int) == window.windowNumber }
    }

    private func write(_ shot: Shot) throws -> URL? {
        guard let folder else { return nil }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "\(shot.name).png")
        try shot.png.write(to: file)
        return file
    }
}

// The window's background behind the view, as a window draws it in its appearance.
private final class Backdrop: NSView {
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
    }
}
