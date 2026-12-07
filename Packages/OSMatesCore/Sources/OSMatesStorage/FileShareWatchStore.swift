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
        try record(of: id).read(ShareBaseline.self)
    }

    public func save(_ baseline: ShareBaseline, of id: VirtualMachineID) throws {
        try record(of: id).write(baseline)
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

    private func record(of id: VirtualMachineID) -> JSONRecordFile {
        JSONRecordFile(file: file(of: id), formatting: [.sortedKeys], isoDates: true, folderPermissions: 0o700)
    }
}
