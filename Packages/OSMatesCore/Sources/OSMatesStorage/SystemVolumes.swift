import Foundation
import OSMatesApplication
import OSMatesDomain

// Foundation's view of the Mac's volumes, and plain bookmarks: no OSMates process runs in App Sandbox, where a
// bookmark would need a security scope (ADR-0159).
public struct SystemVolumes: HostVolumes {
    private static let keys: [URLResourceKey] = [
        .volumeUUIDStringKey, .volumeLocalizedNameKey, .volumeTypeNameKey, .volumeIsInternalKey,
        .volumeIsRemovableKey, .volumeIsEjectableKey, .volumeIsLocalKey, .volumeIsReadOnlyKey, .volumeURLKey,
    ]

    public init() {}

    public func attached() -> [HostVolume] {
        let urls =
            FileManager.default.mountedVolumeURLs(
                includingResourceValuesForKeys: Self.keys, options: [.skipHiddenVolumes])
            ?? []
        return urls.compactMap(Self.volume(at:))
    }

    // A new URL: one keeps the values it read until its run loop turns, and osmatesd's never does.
    public func volume(holding url: URL) -> HostVolume? {
        guard let values = try? URL(filePath: url.path).resourceValues(forKeys: [.volumeURLKey]),
            let root = values.volume
        else { return nil }
        return Self.volume(at: URL(filePath: root.path, directoryHint: .isDirectory))
    }

    private static func volume(at root: URL) -> HostVolume? {
        guard let values = try? root.resourceValues(forKeys: Set(keys)), let id = values.volumeUUIDString else {
            return nil
        }
        return HostVolume(
            url: root, id: id, name: values.volumeLocalizedName ?? root.lastPathComponent,
            format: values.volumeTypeName, isInternal: values.volumeIsInternal ?? false,
            isRemovable: values.volumeIsRemovable ?? false, isEjectable: values.volumeIsEjectable ?? false,
            isLocal: values.volumeIsLocal ?? false, isReadOnly: values.volumeIsReadOnly ?? true)
    }

    public func bookmark(of folder: URL) throws -> Data {
        do {
            return try URL(filePath: folder.path, directoryHint: .isDirectory).bookmarkData(
                options: [], includingResourceValuesForKeys: [.volumeUUIDStringKey], relativeTo: nil)
        } catch {
            throw StorageError.writeFailed(folder.path, error.localizedDescription)
        }
    }

    // Never mounts a volume or shows the person anything; a bookmark that resolves elsewhere than its volume is the
    // caller's to check.
    public func resolve(_ bookmark: Data) -> (url: URL, isStale: Bool)? {
        var isStale = false
        guard
            let url = try? URL(
                resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], relativeTo: nil,
                bookmarkDataIsStale: &isStale)
        else { return nil }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue else {
            return nil
        }
        return (URL(filePath: url.path, directoryHint: .isDirectory), isStale)
    }
}
