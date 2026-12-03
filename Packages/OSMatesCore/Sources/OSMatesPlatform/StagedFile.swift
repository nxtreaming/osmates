import Darwin
import Foundation

// A write that fails leaves the file the person chose as it was.
public struct StagedFile: Sendable {
    public let handle: FileHandle
    private let destination: URL
    private let folder: URL
    private let written: URL

    public init(replacing destination: URL, mode: mode_t = 0o644) throws {
        folder = try FileManager.default.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        written = folder.appending(path: destination.lastPathComponent)
        let descriptor = open(
            written.path(percentEncoded: false), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard descriptor >= 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        self.destination = destination
    }

    public func commit() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try handle.synchronize()
        try handle.close()
        if FileManager.default.fileExists(atPath: destination.path(percentEncoded: false)) {
            _ = try FileManager.default.replaceItemAt(
                destination, withItemAt: written, options: [.usingNewMetadataOnly])
        } else {
            try FileManager.default.moveItem(at: written, to: destination)
        }
    }

    public func discard() {
        try? handle.close()
        try? FileManager.default.removeItem(at: folder)
    }
}
