import Foundation

// How Command reaches a Windows or Linux guest from the machine's window (ADR-0054): Mac Style makes ⌘C Ctrl+C,
// PC Style makes Command the Windows or Super key. Agents' keys go as they name them either way.
public enum ShortcutProfile: String, Codable, Hashable, Sendable, CaseIterable {
    case mac
    case pc

    // Nil for a macOS guest, which gets the Mac's keys as they are; Mac Style when nothing was chosen.
    public static func effective(_ chosen: ShortcutProfile?, for system: GuestOperatingSystem?) -> ShortcutProfile? {
        system == .macOS ? nil : chosen ?? .mac
    }

    public static func validate(for system: GuestOperatingSystem?) throws {
        guard system != .macOS else { throw ShortcutProfileError.notOnMacOS }
    }
}

public enum ShortcutProfileError: Error, Hashable, Sendable, CustomStringConvertible {
    case notOnMacOS

    public var description: String {
        "macOS machines get the Mac's keys as they are."
    }
}
