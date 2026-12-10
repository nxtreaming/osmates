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

    // Only what osmatesd writes for the machine: nil for a folder that is not a clean name; a record whose file is not
    // one, whose identifier is not the machine's for its app, whose hash is not a code directory hash, or whose app or
    // file repeats an earlier record's is left out.
    public func checked(for machine: VirtualMachineID) -> LauncherIndex? {
        guard LauncherNaming.isClean(folder) else { return nil }
        var apps = Set<String>()
        var files = Set<String>()
        let kept = launchers.filter { record in
            LauncherNaming.isClean(record.file)
                && record.identifier == LauncherNaming.bundleIdentifier(machine: machine, app: record.app)
                && record.codeDirectoryHash.isASCIIHex(count: 40, allowingUppercase: false)
                && record.icon.isASCIIHex(count: 64, allowingUppercase: false)
                && apps.insert(record.app).inserted
                && files.insert(record.file.folding(options: [.caseInsensitive], locale: nil)).inserted
        }
        return LauncherIndex(folder: folder, launchers: kept)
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
    // Signs the launcher and answers its code directory hash in hexadecimal; refused when a bundle that is not the
    // machine's launcher has the file's name.
    func write(_ launcher: LauncherBundle) throws -> String
    // Only a bundle whose Info.plist names the machine.
    func remove(file: String, folder: String, of machine: VirtualMachineID)
    // Every launcher of the machine in the folder, by the machine its Info.plist names, and the folder once empty.
    func removeLaunchers(of machine: VirtualMachineID, folder: String)
    // The names of the bundles in the folder that are not the machine's launchers, which its launchers do not take.
    func foreignFiles(in folder: String, of machine: VirtualMachineID) -> Set<String>
    // The folders under Applications/OSMates.
    func folders() -> [String]
    // False when the folder is not there or the new one is taken; a change of letter case alone moves it.
    func moveFolder(_ folder: String, to new: String) -> Bool
    func open(file: String, folder: String) async throws
}
