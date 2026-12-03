import Foundation
import OSMatesDomain

// The Mac's attached volumes, and bookmarks to folders on them (ADR-0159). No OSMates process runs in App Sandbox, so a
// bookmark carries no security scope.
public protocol HostVolumes: Sendable {
    // Every attached volume the Finder shows, the startup volume included.
    func attached() -> [HostVolume]
    // The attached volume that holds `url`, which exists; nil when it cannot be read.
    func volume(holding url: URL) -> HostVolume?
    func bookmark(of folder: URL) throws -> Data
    // Where the bookmark's folder is now, without mounting its volume or asking the person; nil while its volume is
    // not attached or the folder is gone. A stale bookmark still finds the folder, and is to be made again from it.
    func resolve(_ bookmark: Data) -> (url: URL, isStale: Bool)?
}

public struct HostVolume: Hashable, Sendable {
    // Where it is mounted.
    public var url: URL
    public var id: String
    public var name: String
    public var format: String?
    public var isInternal: Bool
    public var isRemovable: Bool
    public var isEjectable: Bool
    public var isLocal: Bool
    public var isReadOnly: Bool

    public init(
        url: URL, id: String, name: String, format: String? = MachineVolume.apfs, isInternal: Bool = true,
        isRemovable: Bool = false, isEjectable: Bool = false, isLocal: Bool = true, isReadOnly: Bool = false
    ) {
        self.url = url
        self.id = id
        self.name = name
        self.format = format
        self.isInternal = isInternal
        self.isRemovable = isRemovable
        self.isEjectable = isEjectable
        self.isLocal = isLocal
        self.isReadOnly = isReadOnly
    }

    // ADR-0132 point 6: a volume that can leave the Mac.
    public var canLeaveTheMac: Bool {
        isRemovable || isEjectable || !isInternal
    }

    public var refusal: VolumeRefusal? {
        MachineVolume.refusal(format: format, isLocal: isLocal, isReadOnly: isReadOnly)
    }
}
