import Foundation
import OSMatesDomain

// A license file opened from Finder, the file importer, a drop or `osmates license install`. It reads a byte past the
// bound, which install refuses as too large, without reading the rest.
public enum LicenseFileReader {
    @concurrent
    public static func read(_ url: URL) async throws(LicenseError) -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            return try handle.read(upToCount: LicenseFile.maximumSize + 1) ?? Data()
        } catch {
            throw .unreadable(error.localizedDescription)
        }
    }
}
