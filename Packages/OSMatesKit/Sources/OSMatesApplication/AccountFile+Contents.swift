import Foundation
import OSMatesDomain

extension AccountFile {
    // Read no further than the official client takes, so a larger file is refused unread.
    public static func contents(of file: URL) throws -> Data {
        let accessing = file.startAccessingSecurityScopedResource()
        defer {
            if accessing { file.stopAccessingSecurityScopedResource() }
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maximumSize + 1) ?? Data()
        guard data.count <= maximumSize else { throw ServiceError.accountFileRefused(.notOSMates) }
        return data
    }
}
