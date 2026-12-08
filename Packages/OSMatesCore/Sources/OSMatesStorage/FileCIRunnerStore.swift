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
        try JSONRecordFile(file: file).read(CIRunnerRecord.self) ?? CIRunnerRecord()
    }

    public func save(_ record: CIRunnerRecord) throws {
        try JSONRecordFile(file: file).write(record)
    }
}
