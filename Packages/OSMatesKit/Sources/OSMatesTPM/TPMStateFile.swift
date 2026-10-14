import CryptoKit
import Foundation

// libtpms's blob has no digest of its own (ADR-0051).
enum TPMStateFile {
    static let magic = Data("OSMTPM".utf8) + [0x00, 0x01]
    static let headerSize = 48
    // libtpms's permanent state is about 6 KiB, and its NV memory at most 173 KiB.
    static let maximumSize = 1 << 20

    enum Problem: Error, Hashable {
        case short(Int)
        case foreign
        case length(named: UInt64, found: Int)
        case digest
        case tooLarge(Int)

        var reason: String {
            switch self {
            case .short(let size): "it has \(size) bytes, fewer than OSMates' header of \(TPMStateFile.headerSize)"
            case .foreign: "it does not begin with OSMates' header"
            case .length(let named, let found): "its header names \(named) bytes of state, and \(found) follow"
            case .digest: "its state does not have the SHA-256 its header names"
            case .tooLarge(let size): "it has \(size) bytes, more than a TPM's state takes"
            }
        }
    }

    static func encode(_ blob: Data) -> Data {
        var file = magic
        withUnsafeBytes(of: UInt64(blob.count).littleEndian) { file.append(contentsOf: $0) }
        file.append(contentsOf: SHA256.hash(data: blob))
        return file + blob
    }

    static func decode(_ file: Data) throws(Problem) -> Data {
        let file = Data(file)
        guard file.count <= maximumSize else { throw .tooLarge(file.count) }
        guard file.count >= headerSize else { throw .short(file.count) }
        guard file.prefix(magic.count) == magic else { throw .foreign }
        let named = file[8..<16].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let blob = file.subdata(in: headerSize..<file.count)
        guard named == UInt64(blob.count) else { throw .length(named: named, found: blob.count) }
        guard Data(SHA256.hash(data: blob)) == file.subdata(in: 16..<headerSize) else { throw .digest }
        return blob
    }
}
