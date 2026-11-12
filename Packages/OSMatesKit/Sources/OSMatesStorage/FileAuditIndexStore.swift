import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain

// The machines of each closed file of the trail, a JSON file each under the cache folder, which only their owner reads:
// the trail rebuilds what is missing (ADR-0098 point 10).
public struct FileAuditIndexStore: AuditIndexStore {
    public static var defaultFolder: URL {
        URL.cachesDirectory.appending(path: "OSMates/AuditMachines", directoryHint: .isDirectory)
    }

    private static let suffix = ".json"

    public let folder: URL

    public init(folder: URL = FileAuditIndexStore.defaultFolder) {
        self.folder = folder
    }

    private func url(_ file: String) throws -> URL {
        guard AuditFile.firstSeq(of: file) != nil, !file.contains("/") else {
            throw StorageError.writeFailed(file, "not a file of the trail")
        }
        return folder.appending(path: file + Self.suffix)
    }

    public func summaries() throws -> [String: AuditFileMachines] {
        guard FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) else { return [:] }
        var summaries: [String: AuditFileMachines] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
        where name.hasSuffix(Self.suffix) {
            let file = String(name.dropLast(Self.suffix.count))
            guard AuditFile.firstSeq(of: file) != nil,
                let data = try? Data(contentsOf: folder.appending(path: name)),
                let summary = try? JSONDecoder().decode(AuditFileMachines.self, from: data)
            else { continue }
            summaries[file] = summary
        }
        return summaries
    }

    // Through a file beside it and a rename, so a reader finds the whole summary or none.
    public func save(_ summary: AuditFileMachines, of file: String) throws {
        let target = try url(file)
        let staged = folder.appending(path: ".\(file)\(Self.suffix).\(UUID())")
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(summary)
            guard
                FileManager.default.createFile(
                    atPath: staged.path, contents: data, attributes: [.posixPermissions: 0o600])
            else { throw StorageError.writeFailed(target.path, String(cString: strerror(errno))) }
            guard rename(staged.path, target.path) == 0 else {
                throw StorageError.writeFailed(target.path, String(cString: strerror(errno)))
            }
        } catch {
            unlink(staged.path)
            if let error = error as? StorageError { throw error }
            throw StorageError.writeFailed(target.path, error.localizedDescription)
        }
    }

    public func remove(_ file: String) throws {
        let target = try url(file)
        guard unlink(target.path) == 0 || errno == ENOENT else {
            throw StorageError.writeFailed(target.path, String(cString: strerror(errno)))
        }
    }
}
