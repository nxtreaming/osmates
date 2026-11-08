import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import os

// A content view and not applicationIconImage, so the app switcher, alerts and About keep the app's icon (ADR-0009).
@MainActor
public enum DockPresence {
    private static var tile: DockTileModel?
    private static var appearance: NSKeyValueObservation?
    // The group run's checks time the reads, looks and changes against `vm wait` with `log stream --level debug`.
    nonisolated private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "dock")

    public static func source(_ runner: VirtualMachineRunner) -> DockTileModel.Source {
        let source = DockTileModel.Source(runner: runner)
        return DockTileModel.Source(
            countedFrame: {
                let frame = await source.countedFrame()
                let text = frame.map(String.init(describing:)) ?? "none"
                logger.debug("The Dock tile reads frame \(text, privacy: .public)")
                return frame
            },
            picture: { maxPixelSize in
                logger.debug("The Dock tile looks at the screen")
                return try await source.picture(maxPixelSize)
            })
    }

    public static func show(_ tile: DockTileModel) {
        NSApp.setActivationPolicy(.regular)
        Self.tile = tile
        follow()
        // The app's icon has a dark variant.
        appearance = NSApp.observe(\.effectiveAppearance) { _, _ in
            Task { @MainActor in
                if NSApp.dockTile.contentView != nil {
                    NSApp.dockTile.display()
                }
            }
        }
    }

    private static func follow() {
        withObservationTracking {
            draw(tile?.screen, on: NSApp.dockTile)
        } onChange: {
            Task { @MainActor in follow() }
        }
    }

    static func draw(_ screen: Screenshot?, on dockTile: NSDockTile) {
        if let screen {
            let view =
                dockTile.contentView as? DockTileView
                ?? DockTileView(
                    frame: NSRect(origin: .zero, size: dockTile.size),
                    appIcon: NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath))
            view.screen = screen
            dockTile.contentView = view
            logger.debug("The Dock tile shows the screen at \(screen.width)x\(screen.height)")
        } else if dockTile.contentView != nil {
            dockTile.contentView = nil
            logger.debug("The Dock tile shows the app's icon")
        } else {
            return
        }
        dockTile.display()
    }
}

public final class DockTileView: NSView {
    public var screen: Screenshot? {
        didSet {
            image = screen.flatMap { NSImage(data: $0.png) }
            needsDisplay = true
        }
    }

    private var image: NSImage?
    private let appIcon: NSImage

    public init(frame: NSRect, appIcon: NSImage) {
        self.appIcon = appIcon
        super.init(frame: frame)
        // NSDockTile asks a content view to take the tile's size.
        autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    // The margin of macOS' app icon grid: 100 of 1,024 points on each side.
    static let gridMargin: CGFloat = 100 / 1024

    struct Layout: Equatable {
        var screen: CGRect
        var icon: CGRect
    }

    // In the view's coordinates, y up.
    static func layout(
        width: Int, height: Int, in bounds: CGRect, direction: NSUserInterfaceLayoutDirection, backingScale: CGFloat
    ) -> Layout {
        let margin = (bounds.width * gridMargin).rounded()
        let screen = DisplayLayout.frame(
            width: width, height: height, in: bounds.insetBy(dx: margin, dy: margin), backingScale: backingScale)
        let side = (bounds.width / 3).rounded()
        let x = direction == .rightToLeft ? bounds.minX : bounds.maxX - side
        return Layout(screen: screen, icon: CGRect(x: x, y: bounds.minY, width: side, height: side))
    }

    public override func draw(_ dirtyRect: NSRect) {
        guard let screen, let image else { return }
        let layout = Self.layout(
            width: screen.width, height: screen.height, in: bounds, direction: userInterfaceLayoutDirection,
            backingScale: window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        // A tile's view has no window to set the appearance its icon draws in.
        effectiveAppearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.current?.imageInterpolation = .high
            image.draw(in: layout.screen)
            appIcon.draw(in: layout.icon)
        }
    }
}
