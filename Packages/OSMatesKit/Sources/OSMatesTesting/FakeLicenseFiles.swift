import Foundation
import OSMatesDomain
import Synchronization

// License files in memory by name, read as LicenseModel reads one; a name never added can't be read.
public final class FakeLicenseFiles: Sendable {
    private let files = Mutex<[String: Data]>([:])

    public init() {}

    public func add(_ contents: String, named name: String = "Acme.osmateslicense") -> URL {
        files.withLock { $0[name] = Data(contents.utf8) }
        return URL(filePath: "/Licenses").appending(path: name)
    }

    public func read(_ url: URL) throws(LicenseError) -> Data {
        guard let contents = files.withLock({ $0[url.lastPathComponent] }) else {
            throw .unreadable("The file doesn't exist.")
        }
        return contents
    }
}
