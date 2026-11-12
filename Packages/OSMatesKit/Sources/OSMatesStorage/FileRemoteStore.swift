import Foundation
import OSMatesApplication
import OSMatesDomain

// osmatesd alone writes these: 0600, written whole (ADR-0150 point 6, ADR-0151 point 4).
public struct FileRemoteStore: RemoteStore {
    public let folder: URL

    public init(folder: URL = Self.defaultFolder) {
        self.folder = folder
    }

    public static var defaultFolder: URL {
        URL.applicationSupportDirectory.appending(path: "OSMates/Remote", directoryHint: .isDirectory)
    }

    var settingsFile: URL { folder.appending(path: "settings.json") }
    var tokensFile: URL { folder.appending(path: "tokens.json") }
    // The Macs that may connect here and those this Mac reaches (ADR-0151 point 4).
    var devicesFile: URL { folder.appending(path: "devices.json") }
    // Cloud clients' registrations and grants, with the digests of their tokens (ADR-0194).
    var cloudFile: URL { folder.appending(path: "cloud.json") }

    public func loadSettings() throws -> RemoteSettings {
        try read(settingsFile) ?? RemoteSettings()
    }

    public func saveSettings(_ settings: RemoteSettings) throws {
        try write(settings, to: settingsFile)
    }

    public func loadTokens() throws -> RemoteTokenBook {
        try read(tokensFile) ?? RemoteTokenBook()
    }

    public func saveTokens(_ book: RemoteTokenBook) throws {
        try write(book, to: tokensFile)
    }

    public func loadDevices() throws -> RemoteDeviceBook {
        try read(devicesFile) ?? RemoteDeviceBook()
    }

    public func saveDevices(_ book: RemoteDeviceBook) throws {
        try write(book, to: devicesFile)
    }

    public func loadCloudClients() throws -> CloudClientBook {
        try read(cloudFile) ?? CloudClientBook()
    }

    public func saveCloudClients(_ book: CloudClientBook) throws {
        try write(book, to: cloudFile)
    }

    private func read<Value: Decodable>(_ file: URL) throws -> Value? {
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
            return try decoder.decode(Value.self, from: data)
        } catch {
            throw StorageError.readFailed(file.path, String(describing: error))
        }
    }

    private func write(_ value: some Encodable, to file: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw StorageError.writeFailed(folder.path, error.localizedDescription)
        }
        try DurableFile.replace(file, with: try encoder.encode(value))
    }
}
