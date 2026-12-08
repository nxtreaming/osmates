import Foundation

// Only osmatesd writes these files: a missing file holds no record and a save replaces the file whole.
struct JSONRecordFile {
    let file: URL
    var formatting: JSONEncoder.OutputFormatting = [.prettyPrinted, .sortedKeys]
    var isoDates = false
    var folderPermissions: Int?

    func read<Record: Decodable>(_: Record.Type) throws -> Record? {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return nil
        } catch {
            throw StorageError.readFailed(file.path, error.localizedDescription)
        }
        let decoder = JSONDecoder()
        if isoDates {
            decoder.dateDecodingStrategy = .iso8601
        }
        do {
            return try decoder.decode(Record.self, from: data)
        } catch {
            throw StorageError.readFailed(file.path, String(describing: error))
        }
    }

    func write(_ record: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = formatting
        if isoDates {
            encoder.dateEncodingStrategy = .iso8601
        }
        let folder = file.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true,
                attributes: folderPermissions.map { [.posixPermissions: $0] })
        } catch {
            throw StorageError.writeFailed(folder.path, error.localizedDescription)
        }
        try DurableFile.replace(file, with: try encoder.encode(record))
    }
}
