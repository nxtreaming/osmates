import Foundation

// Writes a planned change over the file it was planned from, or the target of its symlink: nothing when the file
// changed since the plan, a backup of what was there first, and a temporary file with the file's mode renamed over it.
struct ConfigurationFileWriter {
    // For a file the change makes, and the mode of its own folder when the change makes it.
    var fileMode = 0o600
    var directoryMode: Int?

    func apply(_ change: ConfigurationChange) throws {
        guard change.updated != nil || change.deletesFile else { return }
        let manager = FileManager.default
        let target = change.file.resolvingSymlinksInPath()
        guard try Self.contents(of: target) == change.original else { throw ClientError.changedSincePlan(change.file) }
        if change.deletesFile {
            do {
                try manager.removeItem(at: target)
            } catch {
                throw ClientError.writeFailed(change.file, error.localizedDescription)
            }
            return
        }
        guard let updated = change.updated else { return }
        let mode = (try? manager.attributesOfItem(atPath: target.path))?[.posixPermissions] as? Int ?? fileMode
        if let backup = change.backup {
            try? manager.removeItem(at: backup)
            try manager.copyItem(at: target, to: backup)
        }
        let directory = target.deletingLastPathComponent()
        if !manager.fileExists(atPath: directory.path) {
            // Folders above the file's own follow the umask, as `mkdir -p` makes them.
            try manager.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.createDirectory(
                at: directory, withIntermediateDirectories: false,
                attributes: directoryMode.map { [.posixPermissions: $0] })
        }
        let temporary = directory.appending(path: ".\(target.lastPathComponent).osmates-\(UUID().uuidString)")
        // Created with its final mode, as the contents can hold secrets.
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(mode))
        guard descriptor >= 0 else { throw ClientError.writeFailed(change.file, String(cString: strerror(errno))) }
        do {
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try handle.write(contentsOf: updated)
            try handle.close()
            try manager.setAttributes([.posixPermissions: mode], ofItemAtPath: temporary.path)
            guard rename(temporary.path, target.path) == 0 else {
                throw ClientError.writeFailed(change.file, String(cString: strerror(errno)))
            }
        } catch {
            try? manager.removeItem(at: temporary)
            throw error
        }
    }

    static func contents(of file: URL) throws -> Data? {
        FileManager.default.fileExists(atPath: file.path) ? try Data(contentsOf: file) : nil
    }

    // The file a link names, as a change plans from it.
    static func read(_ file: URL) throws -> Data? {
        do {
            return try contents(of: file.resolvingSymlinksInPath())
        } catch {
            throw ClientError.malformedFile(file, error.localizedDescription)
        }
    }

    static func text(of data: Data, file: URL) throws -> String {
        guard let text = String(validating: data, as: UTF8.self) else {
            throw ClientError.malformedFile(file, "it is not UTF-8 text.")
        }
        return text
    }

    // A file a configuration manager links from a read-only store gets `edit` from the person instead.
    static func checkWritable(_ change: ConfigurationChange, handEdit edit: ClientError.HandEdit) throws {
        let manager = FileManager.default
        let target = change.file.resolvingSymlinksInPath()
        let folder = target.deletingLastPathComponent()
        let writable =
            manager.fileExists(atPath: target.path)
            ? manager.isWritableFile(atPath: target.path) && manager.isWritableFile(atPath: folder.path)
            : !manager.fileExists(atPath: folder.path) || manager.isWritableFile(atPath: folder.path)
        guard writable else { throw ClientError.readOnly(change.file, edit) }
    }

    // Lines without their LF, so that joining them with LF gives the text back byte for byte; a CR stays.
    static func lines(_ text: String) -> [String] {
        text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map {
            String(Substring($0))
        }
    }

    static func trimmed(_ line: String) -> String {
        line.hasSuffix("\r") ? String(line.dropLast()) : line
    }

    // One of `markers`, then `line`: the two lines an editor adds.
    static func markedRange(in lines: [String], markers: [String], line: String) -> Range<Int>? {
        guard lines.count > 1 else { return nil }
        let index = (0..<lines.count - 1).first { index in
            markers.contains(trimmed(lines[index])) && trimmed(lines[index + 1]) == line
        }
        return index.map { $0..<$0 + 2 }
    }
}
