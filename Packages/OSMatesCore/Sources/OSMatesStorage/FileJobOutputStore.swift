import Foundation
import OSMatesApplication
import OSMatesDomain

// Jobs' output in files under the cache folder, which a starting daemon empties: jobs end with the daemon.
public actor FileJobOutputStore: JobOutputStore {
    public static var defaultFolder: URL {
        URL.cachesDirectory.appending(path: "OSMates/Jobs", directoryHint: .isDirectory)
    }

    private let folder: URL
    private var handles: [URL: FileHandle] = [:]

    public init(folder: URL = FileJobOutputStore.defaultFolder) {
        self.folder = folder
        try? FileManager.default.removeItem(at: folder)
    }

    private func file(_ stream: GuestOutputStream, of job: JobID) -> URL {
        folder.appending(path: job.description, directoryHint: .isDirectory).appending(path: stream.rawValue)
    }

    public func append(_ data: Data, to stream: GuestOutputStream, of job: JobID) async throws {
        let url = file(stream, of: job)
        do {
            if handles[url] == nil {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: url.path, contents: nil)
                handles[url] = try FileHandle(forUpdating: url)
            }
            guard let handle = handles[url] else { return }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {
            throw StorageError.writeFailed(url.path, error.localizedDescription)
        }
    }

    public func read(_ stream: GuestOutputStream, of job: JobID, at offset: UInt64, length: Int) async throws -> Data {
        let url = file(stream, of: job)
        guard let handle = handles[url] else { return Data() }
        do {
            try handle.seek(toOffset: offset)
            return try handle.read(upToCount: length) ?? Data()
        } catch {
            throw StorageError.writeFailed(url.path, error.localizedDescription)
        }
    }

    public func remove(_ job: JobID) async {
        for stream in GuestOutputStream.allCases {
            try? handles.removeValue(forKey: file(stream, of: job))?.close()
        }
        try? FileManager.default.removeItem(at: folder.appending(path: job.description, directoryHint: .isDirectory))
    }
}
