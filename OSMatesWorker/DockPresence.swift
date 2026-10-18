import AppKit
import OSMatesDomain

// Only the icon can differ between instances: macOS has no public API to rename one running instance (spike S2).
// Each machine shows the app's own icon with a name tag, so every tile reads as OSMates and still tells itself apart.
enum DockPresence {
    static func show(for spec: VirtualMachineSpec) {
        NSApp.setActivationPolicy(.regular)
        NSApp.applicationIconImage = icon(for: spec)
    }

    // A copy to the Mac shows here, since the machine's window has just gone behind (ADR-0045).
    static func badge(for status: ClipboardStatus) {
        guard case .copying(.toMac, let fraction) = status.channel else {
            NSApp.dockTile.badgeLabel = nil
            return
        }
        NSApp.dockTile.badgeLabel = "\(Int((fraction ?? 0) * 100))%"
    }

    static func icon(for spec: VirtualMachineSpec) -> NSImage {
        let appIcon = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
        let name = initials(of: spec.name)
        let tagColor = color(for: spec.id.rawValue)
        return NSImage(size: NSSize(width: 512, height: 512), flipped: false) { bounds in
            appIcon.draw(in: bounds)

            let text = NSAttributedString(
                string: name,
                attributes: [.font: NSFont.systemFont(ofSize: 66, weight: .bold), .foregroundColor: NSColor.white])
            let textSize = text.size()
            let height: CGFloat = 100
            let width = max(height, textSize.width + 56)
            // Bottom left, on the front window's corner and clear of the pointer.
            let tag = NSRect(x: 40, y: 22, width: width, height: height)
            let capsule = NSBezierPath(roundedRect: tag, xRadius: height / 2, yRadius: height / 2)
            tagColor.setFill()
            capsule.fill()
            NSColor.white.setStroke()
            capsule.lineWidth = 7
            capsule.stroke()
            text.draw(at: NSPoint(x: tag.midX - textSize.width / 2, y: tag.midY - textSize.height / 2))
            return true
        }
    }

    static func initials(of name: String) -> String {
        let words = name.split { !$0.isLetter && !$0.isNumber }
        let letters = words.count >= 2 ? words.prefix(2).compactMap(\.first) : Array(words.first?.prefix(2) ?? "")
        return String(letters).uppercased()
    }

    private static func color(for id: UUID) -> NSColor {
        let hue = CGFloat(id.uuid.0) / 255
        return NSColor(calibratedHue: hue, saturation: 0.6, brightness: 0.72, alpha: 1)
    }
}
