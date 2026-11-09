import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Volumes as folders a test makes: each is mounted at its folder until detached, when its folder moves aside so that
// its path leads nowhere, as an unmounted volume's does. A bookmark names a volume's UUID and a path under it, which
// resolves only while that volume is attached, and is stale once the volume is mounted elsewhere (ADR-0159).
public final class FakeHostVolumes: HostVolumes {
    private struct Bookmark: Codable {
        var volume: String
        var path: String
        var mountedAt: String
    }

    private struct State {
        var volumes: [HostVolume] = []
        var detached: Set<String> = []
        var bookmarks = 0
    }

    private let state = Mutex(State())

    // The startup volume, mounted at `startup`, which holds the startup library.
    public init(startup: URL, id: String = "STARTUP-0000-4000-8000-000000000000", name: String = "Macintosh HD") {
        state.withLock {
            $0.volumes = [HostVolume(url: startup, id: id, name: name)]
        }
    }

    public func add(_ volume: HostVolume) {
        try? FileManager.default.createDirectory(at: volume.url, withIntermediateDirectories: true)
        state.withLock { state in
            state.volumes.removeAll { $0.id == volume.id }
            state.volumes.append(volume)
            state.detached.remove(volume.id)
        }
    }

    // As the drive is unplugged: nothing reaches its folder until it is attached again.
    public func detach(_ id: String) {
        state.withLock { state in
            guard let volume = state.volumes.first(where: { $0.id == id }), state.detached.insert(id).inserted else {
                return
            }
            try? FileManager.default.moveItem(at: volume.url, to: Self.aside(volume.url))
        }
    }

    public func attach(_ id: String) {
        state.withLock { state in
            guard let volume = state.volumes.first(where: { $0.id == id }), state.detached.remove(id) != nil else {
                return
            }
            try? FileManager.default.moveItem(at: Self.aside(volume.url), to: volume.url)
        }
    }

    private static func aside(_ url: URL) -> URL {
        url.deletingLastPathComponent().appending(path: ".\(url.lastPathComponent).unplugged")
    }

    // Mounted elsewhere, as when macOS mounts it at "Samsung T7 1".
    public func remount(_ id: String, at url: URL) {
        state.withLock { state in
            guard let index = state.volumes.firstIndex(where: { $0.id == id }) else { return }
            let old = state.volumes[index].url
            try? FileManager.default.moveItem(at: old, to: url)
            state.volumes[index].url = url
        }
    }

    public var bookmarksMade: Int {
        state.withLock { $0.bookmarks }
    }

    public func attached() -> [HostVolume] {
        state.withLock { state in state.volumes.filter { !state.detached.contains($0.id) } }
    }

    public func volume(holding url: URL) -> HostVolume? {
        let path = url.standardizedFileURL.path
        return attached()
            .filter { path == $0.url.standardizedFileURL.path || path.hasPrefix($0.url.standardizedFileURL.path + "/") }
            .max { $0.url.path.count < $1.url.path.count }
    }

    public func bookmark(of folder: URL) throws -> Data {
        guard let volume = volume(holding: folder) else { throw CocoaError(.fileNoSuchFile) }
        let relative = String(folder.standardizedFileURL.path.dropFirst(volume.url.standardizedFileURL.path.count))
        state.withLock { $0.bookmarks += 1 }
        return try JSONEncoder().encode(Bookmark(volume: volume.id, path: relative, mountedAt: volume.url.path))
    }

    public func resolve(_ data: Data) -> (url: URL, isStale: Bool)? {
        guard let bookmark = try? JSONDecoder().decode(Bookmark.self, from: data),
            let volume = attached().first(where: { $0.id == bookmark.volume })
        else { return nil }
        let url = URL(filePath: volume.url.path + bookmark.path, directoryHint: .isDirectory)
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue else {
            return nil
        }
        return (url, volume.url.path != bookmark.mountedAt)
    }
}
