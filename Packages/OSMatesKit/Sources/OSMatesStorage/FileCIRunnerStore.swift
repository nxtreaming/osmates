import Foundation
import OSMatesApplication
import OSMatesDomain

// osmatesd alone writes it, whole, beside its other records (ADR-0184).
public struct FileCIRunnerStore: CIRunnerStore {
    public let file: URL

    public init(file: URL = Self.defaultFile) {
        self.file = file
    }

    public static var defaultFile: URL {
        URL.applicationSupportDirectory.appending(path: "OSMates/\(CIRunnerRecord.file)")
    }

    public func load() throws -> CIRunnerRecord {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return CIRunnerRecord()
        } catch {
            throw StorageError.readFailed(file.path, error.localizedDescription)
        }
        do {
            return try JSONDecoder().decode(CIRunnerRecord.self, from: data)
        } catch {
            throw StorageError.readFailed(file.path, String(describing: error))
        }
    }

    public func save(_ record: CIRunnerRecord) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let folder = file.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw StorageError.writeFailed(folder.path, error.localizedDescription)
        }
        try DurableFile.replace(file, with: try encoder.encode(record))
    }
}
