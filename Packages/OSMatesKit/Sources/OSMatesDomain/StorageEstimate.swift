import Foundation

// The space a new machine takes on the library's volume while it is made, and what the volume has for it (ADR-0047).
public struct StorageEstimate: Codable, Hashable, Sendable {
    public var volumeName: String
    // The volume's space for data a person asked to store (volumeAvailableCapacityForImportantUsage).
    public var available: UInt64
    // The image to download, nothing when it is in the cache.
    public var download: UInt64
    // The copy of a handed installation file, which osmatesd reads through its descriptor.
    public var mediaCopy: UInt64
    // The unpacked image and what the system writes while it installs or first boots.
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
// checked once it is copied.
public struct InstallationFileInfo: Codable, Hashable, Sendable {
    public var name: String
    public var size: UInt64

    public init(name: String, size: UInt64) {
        self.name = name
        self.size = size
    }
}
