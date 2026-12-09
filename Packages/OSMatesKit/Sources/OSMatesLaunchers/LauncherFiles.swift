import Foundation
import OSMatesDomain

// A machine's launchers as its bundle in the library keeps them, in launchers.json: the folder they are in under
// Applications and a record of each (ADR-0249 point 12).
public struct LauncherIndex: Codable, Hashable, Sendable {
    public var folder: String
    public var launchers: [LauncherRecord]

    public init(folder: String, launchers: [LauncherRecord]) {
        self.folder = folder
        self.launchers = launchers
    }
}

// One launcher to write: a copy of the template named for its app, with its icon, signed ad hoc.
public struct LauncherBundle: Hashable, Sendable {
    public var machine: VirtualMachineID
    public var app: GuestApp
    public var identifier: String
    public var folder: String
    public var file: String
    public var build: String
    // 256 by 256 premultiplied BGRA, which osmatesd checked against `app.icon`.
    public var pixels: Data

    public init(
        machine: VirtualMachineID, app: GuestApp, identifier: String, folder: String, file: String, build: String,
        pixels: Data
    ) {
        self.machine = machine
        self.app = app
        self.identifier = identifier
        self.folder = folder
        self.file = file
        self.build = build
        self.pixels = pixels
    }
}

// The file side of the launchers: what LauncherStore does on disk and a test's fake records.
public protocol LauncherFiles: Sendable {
    func index(in bundle: URL) -> LauncherIndex?
    func saveIndex(_ index: LauncherIndex?, in bundle: URL) throws
    func icons(in bundle: URL) -> Set<String>
    func icon(_ hash: String, in bundle: URL) -> Data?
    func saveIcon(_ pixels: Data, hash: String, in bundle: URL) throws
    func keepIcons(_ hashes: Set<String>, in bundle: URL)
    // Signs the launcher and answers its code directory hash in hexadecimal.
    func write(_ launcher: LauncherBundle) throws -> String
    func remove(file: String, folder: String)
    // Every launcher of the machine in the folder, by the machine its Info.plist names, and the folder once empty.
    func removeLaunchers(of machine: VirtualMachineID, folder: String)
    // False when the folder is not there or the new one is taken.
    func moveFolder(_ folder: String, to new: String) -> Bool
    func open(file: String, folder: String) async throws
}
