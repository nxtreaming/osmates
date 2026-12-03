import Foundation

// Where a person allows OSMates Agent in a macOS guest's System Settings > Privacy & Security: macOS 27 renamed the
// Accessibility list to Device Control and Data Access (ADR-0081).
public enum MacAccessibilityPane: String, Codable, Hashable, Sendable {
    case accessibility = "Accessibility"
    case deviceControlAndDataAccess = "Device Control and Data Access"

    // From the system the guest agent names, "macOS 27.2"; nil for any other.
    public init?(operatingSystem: String) {
        guard operatingSystem.hasPrefix("macOS "),
            let first = operatingSystem.dropFirst("macOS ".count).split(separator: ".").first, first.isASCIIDigits(),
            let major = Int(first)
        else { return nil }
        self = major >= 27 ? .deviceControlAndDataAccess : .accessibility
    }

    public init?(guest: GuestInfo) {
        self.init(operatingSystem: guest.operatingSystem)
    }

    // This Mac's, for OSMates' own trust on the Mac (ADR-0221).
    public init(host: HostMacOS) {
        self = host.version.major >= 27 ? .deviceControlAndDataAccess : .accessibility
    }

    public var path: String {
        "System Settings > Privacy & Security > \(rawValue)"
    }

    // When the guest's version is not known.
    private static let eitherPath =
        "System Settings > Privacy & Security > \(deviceControlAndDataAccess.rawValue) (\(accessibility.rawValue) "
        + "before macOS 27)"

    public static func path(of pane: MacAccessibilityPane?) -> String {
        pane?.path ?? eitherPath
    }
}
