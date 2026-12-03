import Foundation
import OSMatesApplication
import OSMatesDomain

// The sealed passkeys in the machine's bundle, which the worker that holds the bundle's lock alone reads and writes;
// a write reaches the disk before the guest hears of the passkey (ADR-0199).
public struct FileSecurityKeyStorage: SecurityKeyStorage {
    public let file: URL

    public init(file: URL) {
        self.file = file
    }

    public init(bundle: MachineBundle) {
        file = bundle.securityKey
    }

    public func read() throws -> Data? {
        do {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: Self.largestFile + 1) ?? Data()
            guard data.count <= Self.largestFile else {
                throw StorageError.readFailed(file.path, "it is larger than a security key's passkeys")
            }
            return data
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return nil
        } catch let error as StorageError {
            throw error
        } catch {
            throw StorageError.readFailed(file.path, error.localizedDescription)
        }
    }

    public func write(_ sealed: Data) throws {
        try DurableFile.replace(file, with: sealed)
    }

    static let largestFile = 4 << 20
}
