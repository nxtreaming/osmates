import Foundation
import OSMatesDomain

// What a machine's launchers become for the guest's list of apps: each app with an icon gets one, written again when its
// name, its icon or osmatesd's build changed; an app without its icon yet keeps the one it has; an app that left the list
// loses its launcher (ADR-0249 point 12).
public struct LauncherPlan: Hashable, Sendable {
    public struct Write: Hashable, Sendable {
        public var app: GuestApp
        public var file: String
        public var identifier: String
        // The launcher's file before its name changed.
        public var replacing: String?

        public init(app: GuestApp, file: String, identifier: String, replacing: String? = nil) {
            self.app = app
            self.file = file
            self.identifier = identifier
            self.replacing = replacing
        }
    }

    public var writes: [Write]
    public var removals: [String]
    public var kept: [LauncherRecord]

    public static let maximumLaunchers = 256

    public var isEmpty: Bool {
        writes.isEmpty && removals.isEmpty
    }

    // `icons`: the hashes whose pixels osmatesd has; `taken`: the names of bundles in the folder that are not the
    // machine's launchers. The first 256 apps of the list, in its order, get launchers.
    public init(
        machine: VirtualMachineID, apps: [GuestApp], current: [LauncherRecord], icons: Set<String>, build: String,
        taken foreign: Set<String> = []
    ) {
        var seen = Set<String>()
        let listed = Array(apps.filter { seen.insert($0.id).inserted }.prefix(Self.maximumLaunchers))
        let foreignFolded = Set(foreign.map { $0.folding(options: [.caseInsensitive], locale: nil) })
        // A record whose file another bundle took has no launcher left to keep or remove.
        let present = current.filter {
            !foreignFolded.contains($0.file.folding(options: [.caseInsensitive], locale: nil))
        }
        var records: [String: LauncherRecord] = [:]
        for record in present where records[record.app] == nil {
            records[record.app] = record
        }
        let listedIDs = Set(listed.map(\.id))
        removals = present.filter { !listedIDs.contains($0.app) }.map(\.file)
        kept = []
        writes = []
        // Launchers that keep their file hold their names before a new or renamed one picks its own.
        var pending: [(app: GuestApp, replacing: String?)] = []
        var taken = foreign
        for app in listed {
            let identifier = LauncherNaming.bundleIdentifier(machine: machine, app: app.id)
            guard let record = records[app.id] else {
                if icons.contains(app.icon) { pending.append((app, nil)) }
                continue
            }
            let current =
                record.build == build && record.name == app.name && record.icon == app.icon
                && record.identifier == identifier
            if current || !icons.contains(app.icon) {
                kept.append(record)
                taken.insert(record.file)
            } else if record.name == app.name {
                writes.append(Write(app: app, file: record.file, identifier: identifier))
                taken.insert(record.file)
            } else {
                pending.append((app, record.file))
            }
        }
        for (app, replacing) in pending {
            let file = LauncherNaming.fileName(appName: app.name, taken: taken)
            taken.insert(file)
            let identifier = LauncherNaming.bundleIdentifier(machine: machine, app: app.id)
            writes.append(Write(app: app, file: file, identifier: identifier, replacing: replacing))
        }
    }
}
