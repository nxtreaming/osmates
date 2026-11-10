import Foundation
import OSMatesApplication
import OSMatesDomain

// A running machine's baseline of its writable shares, one file a machine in OSMates' own folder, which no share
// reaches (ADR-0098 point 12, ADR-0168). osmatesd alone writes it, whole.
public struct FileShareWatchStore: ShareWatchStore {
    public let folder: URL

    public init(folder: URL = Self.defaultFolder) {
        self.folder = folder
    }

    public static var defaultFolder: URL {
        URL.applicationSupportDirectory.appending(path: "OSMates/Shares", directoryHint: .isDirectory)
    }

    public func machines() throws -> [VirtualMachineID] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return []
        } catch {
            throw StorageError.readFailed(folder.path, error.localizedDescription)
        }
        return names.compactMap { name in
            guard name.hasSuffix(".json") else { return nil }
            return UUID(uuidString: String(name.dropLast(5))).map(VirtualMachineID.init)
        }
    }

    public func load(_ id: VirtualMachineID) throws -> ShareBaseline? {
        let file = file(of: id)
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return nil
        } catch {
            throw StorageError.readFailed(file.path, error.localizedDescription)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(ShareBaseline.self, from: data)
        } catch {
            throw StorageError.readFailed(file.path, String(describing: error))
        }
    }

    public func save(_ baseline: ShareBaseline, of id: VirtualMachineID) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw StorageError.writeFailed(folder.path, error.localizedDescription)
        }
        try DurableFile.replace(file(of: id), with: try encoder.encode(baseline))
    }

    public func remove(_ id: VirtualMachineID) throws {
        do {
            try FileManager.default.removeItem(at: file(of: id))
        } catch CocoaError.fileNoSuchFile {
            return
        } catch {
            throw StorageError.writeFailed(file(of: id).path, error.localizedDescription)
        }
    }

    private func file(of id: VirtualMachineID) -> URL {
        folder.appending(path: "\(id.rawValue.uuidString).json")
    }
}
