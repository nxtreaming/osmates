import AppKit
import OSMatesDomain
import OSMatesPresentation

// Only the icon can differ between instances: macOS has no public API to rename one running instance (spike S2). The
// worker sets its own through NSApp.applicationIconImage (ADR-0009) and draws it again when the appearance changes,
// since the app's icon has a dark variant.
@MainActor
public enum DockPresence {
    private static var shown: VirtualMachineSpec?
    private static var appearance: NSKeyValueObservation?

    public static func show(for spec: VirtualMachineSpec) {
        NSApp.setActivationPolicy(.regular)
        shown = spec
        draw()
        appearance = NSApp.observe(\.effectiveAppearance) { _, _ in
            Task { @MainActor in draw() }
        }
    }

    private static func draw() {
        guard let shown else { return }
        NSApp.applicationIconImage = DockTile.image(
            appIcon: NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath), name: shown.name, id: shown.id.rawValue)
    }

    // A copy to the Mac shows here, since the machine's window has just gone behind (ADR-0045).
    public static func badge(for status: ClipboardStatus) {
        NSApp.dockTile.badgeLabel = DockTile.badge(for: status)
    }
}

// Each machine's tile is the app's icon with the machine's initials at its lower leading corner as SF Symbols letter
// tiles, white on a system color its ID picks: every tile reads as OSMates and still tells its machine apart.
public enum DockTile {
    public static let tints: [NSColor] = [
        .systemBlue, .systemGreen, .systemOrange, .systemPink, .systemPurple, .systemTeal, .systemIndigo, .systemBrown,
    ]

    // The first letters of two words, or the first two of one; machine names are lowercase letters, digits and hyphens,
    // and SF Symbols has a square tile for each.
    public static func initials(of name: String) -> [Character] {
        let words = name.lowercased().split { !$0.isLetter && !$0.isNumber }
        let letters = words.count >= 2 ? words.prefix(2).compactMap(\.first) : Array(words.first?.prefix(2) ?? "")
        return letters.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    public static func tint(for id: UUID) -> NSColor {
        tints[Int(id.uuid.0) % tints.count]
    }

    // A percentage only while the copy knows how far it is.
    public static func badge(for status: ClipboardStatus) -> String? {
        guard case .copying(.toMac, let fraction?) = status.channel else { return nil }
        return Formats.percent(fraction)
    }

    public static func image(appIcon: NSImage, name: String, id: UUID) -> NSImage {
        let letters = initials(of: name)
        let tint = tint(for: id)
        return NSImage(size: NSSize(width: 512, height: 512), flipped: false) { bounds in
            appIcon.draw(in: bounds)
            let side = (bounds.width * 0.3).rounded()
            let margin = (bounds.width * 0.06).rounded()
            let configuration = NSImage.SymbolConfiguration(pointSize: side, weight: .semibold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [.white, tint]))
            var x = margin
            for letter in letters {
                guard
                    let symbol = NSImage(systemSymbolName: "\(letter).square.fill", accessibilityDescription: nil)?
                        .withSymbolConfiguration(configuration)
                else { continue }
                let scale = side / max(symbol.size.width, symbol.size.height)
                let tile = NSRect(
                    x: x, y: margin, width: symbol.size.width * scale, height: symbol.size.height * scale)
                symbol.draw(in: tile)
                x = tile.maxX + margin / 3
            }
            return true
        }
    }
}
