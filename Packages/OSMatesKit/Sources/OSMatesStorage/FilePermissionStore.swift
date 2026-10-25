import Foundation
import OSMatesApplication
import OSMatesDomain

// Not secret: any process of the person could change it, as it could run `osmates` (ADR-0077 point 4).
public struct FilePermissionStore: PermissionStore {
    public let file: URL

    public init(file: URL = Self.defaultFile) {
        self.file = file
    }

    public static var defaultFile: URL {
        URL.applicationSupportDirectory.appending(path: "OSMates/Permissions.json")
    }

    public func load() throws -> PermissionBook {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile {
            return PermissionBook()
        }
        return try PermissionBook.decode(data)
    }

    public func save(_ book: PermissionBook) throws {
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try book.encoded().write(to: file, options: .atomic)
    }
}
