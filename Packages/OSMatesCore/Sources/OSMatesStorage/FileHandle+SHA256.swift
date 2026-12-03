import CryptoKit
import Foundation
import OSMatesDomain

extension FileHandle {
    // From where the handle stands to the end.
    func sha256() throws -> (size: UInt64, hex: String) {
        var hash = SHA256()
        var size: UInt64 = 0
        while let chunk = try read(upToCount: 1 << 20), !chunk.isEmpty {
            hash.update(data: chunk)
            size += UInt64(chunk.count)
        }
        return (size, hash.finalize().hexText)
    }
}
