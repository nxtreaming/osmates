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
}
