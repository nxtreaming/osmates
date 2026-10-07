import AppKit
import OSMatesDomain

/// Gives each worker instance its own Dock tile: the VM's initials on a colour derived from its identifier.
///
/// Only the icon can differ between instances. The Dock shows the bundle's name for every instance of an app,
/// and macOS has no public API to rename a single running instance (spike S2).
enum DockPresence {
    static func show(for spec: VirtualMachineSpec) {
        NSApp.setActivationPolicy(.regular)
        NSApp.applicationIconImage = icon(for: spec)
    }

    static func icon(for spec: VirtualMachineSpec) -> NSImage {
        let size = NSSize(width: 512, height: 512)
        return NSImage(size: size, flipped: false) { bounds in
            let tile = bounds.insetBy(dx: 50, dy: 50)
            color(for: spec.id.rawValue).setFill()
            NSBezierPath(roundedRect: tile, xRadius: 92, yRadius: 92).fill()

            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 180, weight: .semibold),
                .foregroundColor: NSColor.white,
            ]
            let text = NSAttributedString(string: initials(of: spec.name), attributes: attributes)
            let textSize = text.size()
            text.draw(at: NSPoint(x: tile.midX - textSize.width / 2, y: tile.midY - textSize.height / 2))
            return true
        }
    }

    /// Up to two characters: the first letters of the first two words, or the first two letters of one word.
    static func initials(of name: String) -> String {
        let words = name.split { !$0.isLetter && !$0.isNumber }
        let letters = words.count >= 2 ? words.prefix(2).compactMap(\.first) : Array(words.first?.prefix(2) ?? "")
        return String(letters).uppercased()
    }

    /// A stable, saturated colour for the VM, so the same VM has the same tile every time.
    private static func color(for id: UUID) -> NSColor {
        let hue = CGFloat(id.uuid.0) / 255
        return NSColor(calibratedHue: hue, saturation: 0.55, brightness: 0.75, alpha: 1)
    }
}
