import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Exports in a folder the person or the organization names: each written under a hidden name, synced with F_FULLFSYNC
// and renamed to its own with RENAME_EXCL, so a collector reading the folder sees whole exports only and none is
// written over (ADR-0196). A folder it makes is 0700, a file 0600.
public struct FileAuditExportFiles: AuditExportFiles {
    public init() {}

    private static func failure(_ what: String) -> AuditExportFileError {
        .failed("\(what): \(String(cString: strerror(errno)))")
    }

    public func create(_ name: String, in folder: String, unique: Bool) throws -> any AuditExportWriter {
        guard !name.contains("/"), !name.hasPrefix(".") else {
            throw AuditExportFileError.failed("\(name) is no file name")
        }
        var isFolder: ObjCBool = false
        if FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder) {
            guard isFolder.boolValue else { throw AuditExportFileError.notAFolder(folder) }
        } else {
            do {
                try FileManager.default.createDirectory(
                    atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            } catch {
                throw AuditExportFileError.failed("\(folder) cannot be made: \(error.localizedDescription)")
            }
        }
        for attempt in 1...100 {
            let taken = attempt == 1 ? name : Self.name(name, attempt)
            let path = (folder as NSString).appendingPathComponent(taken)
            guard access(path, F_OK) != 0 else {
                guard unique else { throw AuditExportFileError.exists(path) }
                continue
            }
            let partial = (folder as NSString).appendingPathComponent(AuditExport.partialName(of: taken))
            let descriptor = open(partial, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else {
                guard errno == EEXIST, unique else { throw Self.failure("\(partial) cannot be created") }
                continue
            }
            return FileAuditExportWriter(descriptor: descriptor, partial: partial, path: path)
        }
        throw AuditExportFileError.failed("\(folder) holds no free name for \(name)")
    }

    // `osmates-audit-…-2.jsonl`.
    static func name(_ name: String, _ attempt: Int) -> String {
        guard name.hasSuffix(AuditExport.suffix) else { return "\(name)-\(attempt)" }
        return name.dropLast(AuditExport.suffix.count) + "-\(attempt)" + AuditExport.suffix
    }

    public func exports(in folder: String) throws -> [String] {
        do {
            return try FileManager.default.contentsOfDirectory(atPath: folder).filter(AuditExport.isExport)
        } catch {
            throw AuditExportFileError.failed("\(folder) cannot be read: \(error.localizedDescription)")
        }
    }

    public func remove(_ name: String, in folder: String) throws {
        guard AuditExport.isExport(name) else { throw AuditExportFileError.failed("\(name) is no export") }
        guard unlink((folder as NSString).appendingPathComponent(name)) == 0 || errno == ENOENT else {
            throw Self.failure("\(name) cannot be removed")
        }
    }
}

// One export being written; only its writer's task uses it, and the state's lock keeps a finish and a discard apart.
final class FileAuditExportWriter: AuditExportWriter {
    let path: String
    private let partial: String
    private let descriptor: Mutex<Int32?>

    init(descriptor: Int32, partial: String, path: String) {
        self.descriptor = Mutex(descriptor)
        self.partial = partial
        self.path = path
    }

    deinit {
        discard()
    }

    func write(_ data: Data) throws {
        try descriptor.withLock { descriptor in
            guard let descriptor else { throw AuditExportFileError.failed("\(path) is closed") }
            var written = 0
            while written < data.count {
                let count = data.withUnsafeBytes { bytes in
                    Darwin.write(descriptor, bytes.baseAddress.map { $0 + written }, data.count - written)
                }
                guard count > 0 else {
                    if count < 0, errno == EINTR { continue }
                    throw AuditExportFileError.failed("\(path) cannot be written: \(String(cString: strerror(errno)))")
                }
                written += count
            }
        }
    }

    func finish() throws {
        try descriptor.withLock { descriptor in
            guard let open = descriptor else { throw AuditExportFileError.failed("\(path) is closed") }
            defer {
                Darwin.close(open)
                descriptor = nil
            }
            guard fcntl(open, F_FULLFSYNC) == 0 || fsync(open) == 0 else {
                unlink(partial)
                throw AuditExportFileError.failed("\(path) cannot be synced: \(String(cString: strerror(errno)))")
            }
            guard renamex_np(partial, path, UInt32(RENAME_EXCL)) == 0 else {
                let code = errno
                unlink(partial)
                throw code == EEXIST
                    ? AuditExportFileError.exists(path)
                    : AuditExportFileError.failed("\(path) cannot be named: \(String(cString: strerror(code)))")
            }
        }
    }

    func discard() {
        descriptor.withLock { descriptor in
            guard let open = descriptor else { return }
            Darwin.close(open)
            unlink(partial)
            descriptor = nil
        }
    }
}
