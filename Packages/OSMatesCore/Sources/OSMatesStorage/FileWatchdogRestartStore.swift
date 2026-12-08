import Foundation
import OSMatesApplication
import OSMatesDomain

// osmatesd alone writes it, whole, beside its other records; not in a bundle's config.json (ADR-0158).
public struct FileWatchdogRestartStore: WatchdogRestartStore {
    public let file: URL

    public init(file: URL = Self.defaultFile) {
        self.file = file
    }

    public static var defaultFile: URL {
        URL.applicationSupportDirectory.appending(path: "OSMates/\(Watchdog.record)")
    }

    public func load() throws -> [VirtualMachineID: WatchdogRestarts] {
        try record.read([VirtualMachineID: WatchdogRestarts].self) ?? [:]
    }

    public func save(_ restarts: [VirtualMachineID: WatchdogRestarts]) throws {
        try record.write(restarts)
    }

    private var record: JSONRecordFile {
        JSONRecordFile(file: file, isoDates: true)
    }
}
