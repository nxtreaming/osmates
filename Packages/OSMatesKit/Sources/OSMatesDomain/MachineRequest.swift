import Foundation

public struct MachineRequest: Codable, Hashable, Sendable {
    public var name: String
    public var image: String
    public var cpuCount: Int
    public var memorySize: UInt64
    public var diskSize: UInt64
    public var display: DisplaySpec?
    public var user: String?
    public var authorizedKeys: [String]
    // The name of the installation file the client hands over with the request: an IPSW instead of the newest
    // restore image for macOS, the ISO image of Microsoft's installation media for Windows. It names the file in
    // messages; osmatesd reads the file only through the descriptor it is handed (ADR-0047).
    public var installationFileName: String?
    // The password of the account of a macOS or Windows machine.
    public var password: String?
    // macOS only.
    public var enablesRemoteLogin: Bool
    // Nil gives the machine ClipboardSharing.standard of its system.
    public var clipboard: ClipboardSharing?
    // Set by osmatesd for an agent's session, never by a client (ADR-0077 point 4).
    public var creator: String?
    // A Linux machine from a disk image: its https URL and checksum, or a handed file named by installationFileName,
    // and the person's cloud-init user-data for any Linux machine (ADR-0090).
    public var imageURL: URL?
    public var checksum: ImageChecksum?
    public var userData: GuestUserData?
    // A Windows machine's edition, language, region, keyboards and time zone; nil takes the ISO's and the Mac's. The
    // person's product key, which only the Keychain keeps once the creation is recorded (ADR-0115).
    public var windows: WindowsChoices?
    public var productKey: String?

    public init(
        name: String,
        image: String,
        cpuCount: Int,
        memorySize: UInt64,
        diskSize: UInt64,
        display: DisplaySpec? = nil,
        user: String? = nil,
        authorizedKeys: [String] = [],
        installationFileName: String? = nil,
        password: String? = nil,
        enablesRemoteLogin: Bool = false,
        clipboard: ClipboardSharing? = nil,
        creator: String? = nil,
        imageURL: URL? = nil,
        checksum: ImageChecksum? = nil,
        userData: GuestUserData? = nil,
        windows: WindowsChoices? = nil,
        productKey: String? = nil
    ) {
        self.name = name
        self.image = image
        self.cpuCount = cpuCount
        self.memorySize = memorySize
        self.diskSize = diskSize
        self.display = display
        self.user = user
        self.authorizedKeys = authorizedKeys
        self.installationFileName = installationFileName
        self.password = password
        self.enablesRemoteLogin = enablesRemoteLogin
        self.clipboard = clipboard
        self.creator = creator
        self.imageURL = imageURL
        self.checksum = checksum
        self.userData = userData
        self.windows = windows
        self.productKey = productKey
    }
}

// A new machine from another one, or from one of its snapshots: the same disk, with a new name, identity and network
// address.
public struct CloneRequest: Codable, Hashable, Sendable {
    public var source: String
    public var snapshot: String?
    public var name: String
    // Deleted once it stops.
    public var isEphemeral: Bool
    // Stopped once this host process exits.
    public var ownerProcess: Int32?
    // Nil keeps the source's.
    public var clipboard: ClipboardSharing?
    // Nil keeps the source's; a throwaway run has none (ADR-0043), and neither has an agent's clone (ADR-0077).
    public var shares: [SharedFolder]?
    // Set by osmatesd for an agent's session, never by a client.
    public var creator: String?
    // Settings the clone takes together, over the ones above (ADR-0082).
    public var preset: MachinePreset?
    // Nil keeps the source's; only a preset sets it (ADR-0101).
    public var recording: RecordingSetting?
    // Nil keeps an engine source's, and mutes an agent's clone; a throwaway run and a preset mute it (ADR-0099).
    public var muted: Bool?

    public init(
        source: String, snapshot: String? = nil, name: String, isEphemeral: Bool = false, ownerProcess: Int32? = nil,
        clipboard: ClipboardSharing? = nil, shares: [SharedFolder]? = nil, creator: String? = nil,
        preset: MachinePreset? = nil, recording: RecordingSetting? = nil, muted: Bool? = nil
    ) {
        self.source = source
        self.snapshot = snapshot
        self.name = name
        self.isEphemeral = isEphemeral
        self.ownerProcess = ownerProcess
        self.clipboard = clipboard
        self.shares = shares
        self.creator = creator
        self.preset = preset
        self.recording = recording
        self.muted = muted
    }

    // The request as its preset leaves it.
    public var applyingPreset: CloneRequest {
        preset.map { $0.apply(to: self) } ?? self
    }
}

public enum GuestUserName {
    public static let fallback = "osmates"

    public static func validate(_ name: String) throws {
        let first = Set("abcdefghijklmnopqrstuvwxyz_")
        let rest = first.union("0123456789-")
        guard let head = name.first, first.contains(head), name.count <= 32, name.dropFirst().allSatisfy(rest.contains)
        else { throw MachineConfigurationError.invalidUser(name) }
    }

    public static func suggested(from hostUser: String) -> String {
        let name = hostUser.lowercased()
        return (try? validate(name)) != nil && name != "root" ? name : fallback
    }
}
