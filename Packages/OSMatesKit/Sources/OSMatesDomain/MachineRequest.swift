import Foundation

/// What a client asks for when it creates a machine from an image.
public struct MachineRequest: Codable, Hashable, Sendable {
    public var name: String
    /// The catalog identifier of the image, such as `debian-13`.
    public var image: String
    public var cpuCount: Int
    /// Guest memory in bytes.
    public var memorySize: UInt64
    /// Root disk size in bytes.
    public var diskSize: UInt64
    public var display: DisplaySpec?
    /// The guest account; the daemon picks one from the host user's name when it is nil.
    public var user: String?
    /// SSH public keys allowed to log in to the guest account.
    public var authorizedKeys: [String]

    public init(
        name: String,
        image: String,
        cpuCount: Int,
        memorySize: UInt64,
        diskSize: UInt64,
        display: DisplaySpec? = nil,
        user: String? = nil,
        authorizedKeys: [String] = []
    ) {
        self.name = name
        self.image = image
        self.cpuCount = cpuCount
        self.memorySize = memorySize
        self.diskSize = diskSize
        self.display = display
        self.user = user
        self.authorizedKeys = authorizedKeys
    }
}

/// Names of guest accounts, which follow the portable rules of Linux distributions: a lowercase letter or
/// underscore, then up to 31 lowercase letters, digits, underscores or hyphens.
public enum GuestUserName {
    public static let fallback = "osmates"

    public static func validate(_ name: String) throws {
        let first = Set("abcdefghijklmnopqrstuvwxyz_")
        let rest = first.union("0123456789-")
        guard let head = name.first, first.contains(head), name.count <= 32, name.dropFirst().allSatisfy(rest.contains)
        else { throw MachineConfigurationError.invalidUser(name) }
    }

    /// The host user's name when it is also a valid guest account name, so that paths look the same on both sides;
    /// otherwise `fallback`.
    public static func suggested(from hostUser: String) -> String {
        let name = hostUser.lowercased()
        return (try? validate(name)) != nil && name != "root" ? name : fallback
    }
}
