import Darwin
import Foundation

// A folder only this user can enter, for a disk image's volume: diskutil(8) before macOS 27 mounts only on a folder that
// exists, and creates none.
public struct PrivateMountPoint: Sendable {
    public let url: URL

    public init(in folder: URL = FileManager.default.temporaryDirectory) throws {
        url = folder.appending(path: "osmates-mount-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    // rmdir(2) refuses a folder a volume is still mounted on, or one that holds anything, and leaves it.
    public func remove() throws {
        guard rmdir(url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
