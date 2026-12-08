import Foundation
import OSMatesApplication
import OSMatesDomain

// osmatesd alone writes it, whole, beside its other records.
public struct FileNetworkRecordStore: NetworkRecordStore {
    public let file: URL

    public init(file: URL = Self.defaultFile) {
        self.file = file
    }

    public static var defaultFile: URL {
        URL.applicationSupportDirectory.appending(path: "OSMates/\(NetworkRecords.file)")
    }

    public func load() throws -> NetworkRecords {
        try JSONRecordFile(file: file).read(NetworkRecords.self) ?? NetworkRecords()
    }

    public func save(_ records: NetworkRecords) throws {
        try JSONRecordFile(file: file).write(records)
    }
}
