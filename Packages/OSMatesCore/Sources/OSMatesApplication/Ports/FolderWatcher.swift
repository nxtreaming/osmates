import Foundation
import OSMatesDomain

// Changes below folders of the Mac, which a share's guest hears of (ADR-0082 point 4).
public protocol FolderWatcher: Sendable {
    // A batch per `latency` until the reader stops; `ignoringSelf` drops this process's own writes.
    func watch(_ folders: [String], latency: Duration, ignoringSelf: Bool) -> AsyncStream<[FolderChange]>
}

public struct FolderChange: Hashable, Sendable {
    public var path: String
    // The watcher lost track below the path: the folder is to be looked at again.
    public var mustScan: Bool

    public init(path: String, mustScan: Bool = false) {
        self.path = path
        self.mustScan = mustScan
    }
}
