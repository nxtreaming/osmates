import Darwin
import Foundation

// Where a finished archive goes: nothing is written before it is whole (ADR-0100 point 1).
public enum DiagnosticsFiles {
    // A new file of mode 0600; an existing file or a link is refused, and a write that fails leaves nothing.
    public static func createNew(at url: URL, contents: Data) throws {
        let path = url.path(percentEncoded: false)
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: contents)
            try handle.synchronize()
            try handle.close()
        } catch {
            unlink(path)
            throw error
        }
    }

    // The save panel's Replace: written whole beside the file first, then moved over it, so a failure leaves the old
    // file.
    public static func replace(at url: URL, contents: Data) throws {
        let folder = try FileManager.default.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let written = folder.appending(path: url.lastPathComponent)
        try createNew(at: written, contents: contents)
        if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: written, options: [.usingNewMetadataOnly])
        } else {
            try FileManager.default.moveItem(at: written, to: url)
        }
    }
}
