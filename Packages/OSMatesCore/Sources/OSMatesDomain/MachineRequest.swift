import Foundation

public struct MachineRequest: Codable, Hashable, Sendable {
    // What people call the machine; its host name, nil for one osmatesd makes from the name (ADR-0235).
    public var name: String
    public var hostName: String?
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
    // The machine's languages, region, keyboards and time zone; nil takes the Mac's (ADR-0115, ADR-0125).
    public var locale: LocaleChoices?
    // A Windows machine's edition; nil takes the ISO's. The person's product key, which only the Keychain keeps once
    // the creation is recorded (ADR-0115).
    public var windows: WindowsChoices?
    public var productKey: String?
    // A machine from another app: its identity, which a Linux or macOS machine keeps or takes anew. Its processors and
    // memory of 0 take its settings' (ADR-0117, ADR-0147).
    public var importIdentity: ImportIdentity?
    // Whether its other disks come along; nil is yes (ADR-0147 point 7).
    public var importOtherDisks: Bool?
    // The new machine's egress policy; nil is open (ADR-0086).
    public var egress: EgressPolicy?
    // 3D acceleration; nil takes the template's, or Windows' default, on (ADR-0157, ADR-0193).
    public var acceleratedGraphics: Bool?
    // A Linux machine's Secure Boot; nil turns it on when the image's loader is signed with a key of the framework's
    // defaults (ADR-0167).
    public var secureBoot: Bool?
    // The volume whose library the machine goes in, by its UUID or name; nil is the startup volume's (ADR-0159).
    public var volume: String?
    // The template for Xcode work's Xcode and the agreement to its license (ADR-0179).
    public var xcode: XcodeRequest?
    // The engine of a template that runs on either; nil takes the template's (ADR-0187).
    public var engine: VirtualMachineEngineKind?
    // Linux from an ISO: the ISO's path, which the DVD drive opens at each start until it is ejected (ADR-0204).
    public var disc: URL?
    // Folders of the Mac the machine shares from its first start; the person's alone, as a share added later is
    // (ADR-0043, ADR-0201).
    public var shares: [SharedFolder]?
    // osmatesd starts the machine once it joins the library, also with no client open; nil leaves it stopped
    // (ADR-0233).
    public var start: CreationStart?

    public init(
        name: String,
        hostName: String? = nil,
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
        locale: LocaleChoices? = nil,
        windows: WindowsChoices? = nil,
        productKey: String? = nil,
        importIdentity: ImportIdentity? = nil,
        importOtherDisks: Bool? = nil,
        egress: EgressPolicy? = nil,
        acceleratedGraphics: Bool? = nil,
        secureBoot: Bool? = nil,
        volume: String? = nil,
        xcode: XcodeRequest? = nil,
        engine: VirtualMachineEngineKind? = nil,
        disc: URL? = nil,
        shares: [SharedFolder]? = nil,
        start: CreationStart? = nil
    ) {
        self.name = name
        self.hostName = hostName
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
        self.locale = locale
        self.windows = windows
        self.productKey = productKey
        self.importIdentity = importIdentity
        self.importOtherDisks = importOtherDisks
        self.egress = egress
        self.acceleratedGraphics = acceleratedGraphics
        self.secureBoot = secureBoot
        self.volume = volume
        self.xcode = xcode
        self.engine = engine
        self.disc = disc
        self.shares = shares
        self.start = start
    }

    // An engine the template does not run on keeps the template's, which `problems` refuses.
    public func template(from template: MachineTemplate) -> MachineTemplate {
        engine.flatMap(template.on) ?? template
    }
}

// The start a creation asks for once its machine is ready, which its record keeps across restarts of osmatesd
// (ADR-0233).
public struct CreationStart: Codable, Hashable, Sendable {
    // Without a window, the machine's window waits for the Dock icon or Show Window (ADR-0071).
    public var opensWindow: Bool

    public init(opensWindow: Bool = true) {
        self.opensWindow = opensWindow
    }
}

// What a request asks of a new machine's languages, region, keyboards and time zone; nil takes the Mac's. Each system
// reads the values in its own terms: Windows a display language, a region format, KLIDs and a Windows or IANA zone
// (ADR-0115), macOS preferred languages, a region, Apple layouts and an IANA zone (ADR-0125).
public struct LocaleChoices: Codable, Hashable, Sendable {
    public var languages: [String]?
    public var region: String?
    public var keyboards: [String]?
    public var timeZone: String?

    public init(languages: [String]? = nil, region: String? = nil, keyboards: [String]? = nil, timeZone: String? = nil)
    {
        self.languages = languages
        self.region = region
        self.keyboards = keyboards
        self.timeZone = timeZone
    }

    public var isEmpty: Bool {
        self == LocaleChoices()
    }

    // The command line's and MCP's: comma-separated lists, each entry trimmed; nil when nothing is given.
    public static func parse(language: String?, region: String?, keyboard: String?, timeZone: String?)
        -> LocaleChoices?
    {
        func list(_ text: String?) -> [String]? {
            text.map { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
        }
        func value(_ text: String?) -> String? {
            text.map { $0.trimmingCharacters(in: .whitespaces) }
        }
        let choices = LocaleChoices(
            languages: list(language), region: value(region), keyboards: list(keyboard), timeZone: value(timeZone))
        return choices.isEmpty ? nil : choices
    }
}

// A new machine from another one, or from one of its snapshots: the same disk, with a new name, identity and network
// address.
public struct CloneRequest: Codable, Hashable, Sendable {
    // Nil clones the template for agents: a clone job makes it first when there is none, a request finds it or is
    // refused (ADR-0162).
    public var source: String?
    public var snapshot: String?
    // The clone's name; its host name, nil for one osmatesd makes from the name (ADR-0235).
    public var name: String
    public var hostName: String?
    // Deleted once it stops.
    public var isEphemeral: Bool
    // Stopped once this host process exits; the person's only.
    public var ownerProcess: Int32?
    // Stopped once the asking agent's session ends: osmatesd sets the session's process as the owner (ADR-0143).
    public var boundToSession: Bool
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
    // Nil keeps the source's, so a clone is never wider by default (ADR-0086).
    public var egress: EgressPolicy?
    // Nil keeps the source's disc, or a memory snapshot's; a throwaway run's clone has none, and neither has an agent's
    // (ADR-0152).
    public var keepsDisc: Bool?
    // A macOS clone with its source's machine identifier, so that Xcode's provisioning UDID stays (ADR-0176).
    public var keepsIdentifier: Bool
    // Every agent's client may do on the clone what it may do on the source; the person's only (ADR-0203).
    public var sharesSourceAccess: Bool
    // Clones a running Windows machine whose disk may stall it all the same (ADR-0053).
    public var force: Bool

    public init(
        source: String?, snapshot: String? = nil, name: String, hostName: String? = nil, isEphemeral: Bool = false,
        ownerProcess: Int32? = nil,
        boundToSession: Bool = false, clipboard: ClipboardSharing? = nil, shares: [SharedFolder]? = nil,
        creator: String? = nil,
        preset: MachinePreset? = nil, recording: RecordingSetting? = nil, muted: Bool? = nil,
        egress: EgressPolicy? = nil, keepsDisc: Bool? = nil, keepsIdentifier: Bool = false,
        sharesSourceAccess: Bool = false, force: Bool = false
    ) {
        self.source = source
        self.snapshot = snapshot
        self.name = name
        self.hostName = hostName
        self.isEphemeral = isEphemeral
        self.ownerProcess = ownerProcess
        self.boundToSession = boundToSession
        self.clipboard = clipboard
        self.shares = shares
        self.creator = creator
        self.preset = preset
        self.recording = recording
        self.muted = muted
        self.egress = egress
        self.keepsDisc = keepsDisc
        self.keepsIdentifier = keepsIdentifier
        self.sharesSourceAccess = sharesSourceAccess
        self.force = force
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
