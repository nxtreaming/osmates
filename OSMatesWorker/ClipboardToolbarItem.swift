import AppKit
import OSMatesDomain

final class ClipboardToolbarItem: NSMenuToolbarItem {
    static let identifier = NSToolbarItem.Identifier("com.osmates.OSMates.clipboard")

    private static let choices: [(ClipboardSharing, String)] = [
        (.off, "Off"), (.toGuest, "Mac to Guest"), (.toMac, "Guest to Mac"), (.both, "Both Ways"),
    ]

    private let choose: (ClipboardSharing) -> Void

    init(choose: @escaping (ClipboardSharing) -> Void) {
        self.choose = choose
        super.init(itemIdentifier: Self.identifier)
        label = "Clipboard"
        paletteLabel = "Clipboard"
        toolTip = "How this machine's clipboard meets the Mac's"
        image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "Clipboard")
        show(ClipboardStatus(sharing: .off, channel: .off))
    }

    func show(_ status: ClipboardStatus) {
        let menu = NSMenu(title: "Clipboard")
        // Autoenabling would ignore isEnabled and enable the status lines, which have no action.
        menu.autoenablesItems = false
        for (sharing, title) in Self.choices {
            let item = NSMenuItem(title: title, action: #selector(chose(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = sharing.rawValue
            item.state = status.sharing == sharing ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        for line in Self.lines(for: status) {
            let item = NSMenuItem(title: line, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        self.menu = menu
    }

    @objc private func chose(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let sharing = ClipboardSharing(rawValue: raw) else {
            return
        }
        choose(sharing)
    }

    static func lines(for status: ClipboardStatus) -> [String] {
        let channel =
            switch status.channel {
            case .off: "Not shared with the Mac"
            case .connecting: "Waiting for the guest agent"
            case .ready(let user): "Ready for \(user)"
            case .waitingForSignIn: "Waiting for someone to sign in"
            case .locked(let user): "Waiting for \(user) to unlock the screen"
            case .unavailable(let reason): "Not available: \(reason)"
            case .copying(let direction, let fraction):
                "Copying to \(direction == .toGuest ? "the guest" : "the Mac")"
                    + (fraction.map { String(format: ": %.0f%%", $0 * 100) } ?? "")
            case .failed(let reason): "Failed: \(reason)"
            }
        guard let carry = status.lastCarry else { return [channel] }
        let parts = carry.parts.map(\.rawValue).joined(separator: " and ")
        let time = carry.date.formatted(date: .omitted, time: .shortened)
        var lines = [
            channel,
            "Last: \(parts.isEmpty ? "nothing" : parts) to \(carry.direction == .toGuest ? "the guest" : "the Mac") "
                + "at \(time)",
        ]
        lines += carry.leftOut.map { "Left out \($0.part.rawValue): \($0.reason)" }
        return lines
    }
}
