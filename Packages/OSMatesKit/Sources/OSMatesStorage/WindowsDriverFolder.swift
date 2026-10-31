import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain

// The app's `WindowsDrivers` folder, which also fills a Windows machine's answer disc: each file is read whole and
// handed on only with the SHA-256 the set names (ADR-0114).
public struct WindowsDriverFolder: WindowsDriverFiles {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func contents(of file: WindowsDriverFile) throws -> Data {
        let data: Data
        do {
            data = try Data(contentsOf: url.appending(path: file.folder).appending(path: file.name))
        } catch {
            throw WindowsDriverFileError.missing(file, reason: error.localizedDescription)
        }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == file.sha256 else { throw WindowsDriverFileError.changed(file, sha256: digest) }
        return data
    }
}
