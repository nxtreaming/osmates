import Foundation

// The space a new machine takes on the library's volume while it is made, and what the volume has for it (ADR-0047).
public struct StorageEstimate: Codable, Hashable, Sendable {
    public var volumeName: String
    // The volume's space for data a person asked to store (volumeAvailableCapacityForImportantUsage).
    public var available: UInt64
    // The image to download, nothing when it is in the cache, is an installer's ISO for an image cache on another
    // volume (ADR-0156), or goes to the cache on another volume than the machine's (ADR-0159).
    public var download: UInt64
    // The copy of a handed installation file, which osmatesd reads through its descriptor, or of an installer's ISO
    // from an image cache on another volume (ADR-0156).
    public var mediaCopy: UInt64
    // The unpacked image and the most an install or first boot holds at once.
    public var system: UInt64
    // The disk the machine sees; it takes space only as the guest writes to it.
    public var diskSize: UInt64

    public init(
        volumeName: String, available: UInt64, download: UInt64, mediaCopy: UInt64, system: UInt64, diskSize: UInt64
    ) {
        self.volumeName = volumeName
        self.available = available
        self.download = download
        self.mediaCopy = mediaCopy
        self.system = system
        self.diskSize = diskSize
    }

    public var needed: UInt64 {
        download + mediaCopy + system
    }

    public var isEnough: Bool {
        needed <= available
    }
}

// What osmatesd learnt of a file a client handed it, before a creation copies it. An IPSW's version and needs are
// checked once it is copied; a Windows ISO is read first, with the choices its creation would start from (ADR-0115).
public struct InstallationFileInfo: Codable, Hashable, Sendable {
    public var name: String
    public var size: UInt64
    public var windows: WindowsMediaReading?
    // The ISO's default edition and language with the Mac's region, keyboards and time zone, for the person's session.
    public var windowsDefaults: WindowsSetup?
    // Where the firmware finds a Linux ISO's arm64 loader (ADR-0204).
    public var linuxLoader: String?

    public init(
        name: String, size: UInt64, windows: WindowsMediaReading? = nil, windowsDefaults: WindowsSetup? = nil,
        linuxLoader: String? = nil
    ) {
        self.name = name
        self.size = size
        self.windows = windows
        self.windowsDefaults = windowsDefaults
        self.linuxLoader = linuxLoader
    }
}
