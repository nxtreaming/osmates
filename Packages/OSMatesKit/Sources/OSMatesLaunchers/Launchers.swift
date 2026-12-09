import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain

// A library machine as its launchers need it: its name names their folder, its bundle keeps their records.
public struct LauncherMachine: Hashable, Sendable {
    public var id: VirtualMachineID
    public var name: String
    public var bundle: URL
    // A Windows machine on the engine whose setting is on (ADR-0249 point 15).
    public var launchersOn: Bool

    public init(id: VirtualMachineID, name: String, bundle: URL, launchersOn: Bool) {
        self.id = id
        self.name = name
        self.bundle = bundle
        self.launchersOn = launchersOn
    }
}

public protocol LauncherMachines: Sendable {
    func launcherMachine(_ id: VirtualMachineID) async -> LauncherMachine?
}

// osmatesd's launchers of the guests' apps: what the workers report and open, and what follows each machine
// (ADR-0249 points 12 and 13). Writes run one at a time, inside the actor, as each file call is synchronous.
public actor Launchers: LauncherCatalog, MachineLaunchers {
    static let iconSide = 256

    let files: any LauncherFiles
    let machines: any LauncherMachines
    // osmatesd's own, which every launcher it writes carries.
    public nonisolated let build: String
    private let log: @Sendable (String) -> Void
    // Each machine's last list while icons it asked for are still to come.
    private var pending: [VirtualMachineID: [GuestApp]] = [:]

    public init(
        files: any LauncherFiles, machines: any LauncherMachines, build: String,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.files = files
        self.machines = machines
        self.build = build
        self.log = log
    }

    public func launcherApps(_ apps: [GuestApp], digest: String, of id: VirtualMachineID) async throws
        -> LauncherIconsWanted
    {
        guard let machine = await machines.launcherMachine(id) else { throw ServiceError.unknownMachine(id) }
        guard machine.launchersOn else {
            pending[id] = nil
            remove(machine)
            return LauncherIconsWanted(wanted: [], launchers: [])
        }
        let listed = Array(apps.prefix(LauncherPlan.maximumLaunchers))
        let present = files.icons(in: machine.bundle)
        var asked = Set<String>()
        let wanted = listed.map(\.icon).filter { !present.contains($0) && asked.insert($0).inserted }
        let index = write(listed, for: machine, icons: present)
        pending[id] = wanted.isEmpty ? nil : listed
        return LauncherIconsWanted(wanted: wanted, launchers: index.launchers.map(\.app))
    }

    // Only pixels of the size the agent sends whose hash is the one asked for; the launchers are written once every
    // icon the list asked for came.
    public func launcherIcon(_ icon: String, pixels: Data, of id: VirtualMachineID) async throws {
        guard pixels.count == Self.iconSide * Self.iconSide * 4 else {
            throw ServiceError.invalidInput("An app's icon is 256 by 256 BGRA pixels.")
        }
        guard SHA256.hash(data: pixels).hexText == icon else {
            throw ServiceError.invalidInput("The icon's pixels do not have its hash.")
        }
        guard let machine = await machines.launcherMachine(id), machine.launchersOn,
            let apps = pending[id], apps.contains(where: { $0.icon == icon })
        else { return }
        try files.saveIcon(pixels, hash: icon, in: machine.bundle)
        let present = files.icons(in: machine.bundle)
        guard apps.allSatisfy({ present.contains($0.icon) }) else { return }
        pending[id] = nil
        write(apps, for: machine, icons: present)
    }

    public func openLauncher(of app: String, on id: VirtualMachineID) async throws {
        guard let machine = await machines.launcherMachine(id), machine.launchersOn,
            let index = files.index(in: machine.bundle),
            let record = index.launchers.first(where: { $0.app == app })
        else { throw ServiceError.invalidInput("The app has no launcher.") }
        try await files.open(file: record.file, folder: index.folder)
    }

    public func machineRenamed(_ id: VirtualMachineID, from old: String, to new: String) async {
        guard let machine = await machines.launcherMachine(id), var index = files.index(in: machine.bundle) else {
            return
        }
        let folder = LauncherNaming.folderName(machineName: new)
        guard index.folder != folder else { return }
        guard files.moveFolder(index.folder, to: folder) else {
            log("The launchers of \(new) stay in \(index.folder): its new folder is taken.")
            return
        }
        index.folder = folder
        save(index, of: machine)
    }

    // The bundle has gone with its records, so the folder is found by name and each launcher by its Info.plist.
    public func machineDeleted(_ id: VirtualMachineID, name: String) async {
        pending[id] = nil
        files.removeLaunchers(of: id, folder: LauncherNaming.folderName(machineName: name))
    }

    public func launchersTurnedOff(_ id: VirtualMachineID, name: String) async {
        pending[id] = nil
        guard let machine = await machines.launcherMachine(id) else {
            files.removeLaunchers(of: id, folder: LauncherNaming.folderName(machineName: name))
            return
        }
        remove(machine)
    }

    // The launcher a launcher's session names, by its machine's identifier and its app; nil for none.
    public func record(machine: String, app: String) async -> LauncherRecord? {
        guard let id = VirtualMachineID(machine), let found = await machines.launcherMachine(id), found.launchersOn
        else { return nil }
        return files.index(in: found.bundle)?.launchers.first { $0.app == app }
    }

    // Every launcher of the machine again, for this osmatesd's build, from the names and icons it has; true once each is
    // of this build.
    public func rewrite(machine id: VirtualMachineID) async -> Bool {
        guard let machine = await machines.launcherMachine(id), machine.launchersOn else { return false }
        let apps = (files.index(in: machine.bundle)?.launchers ?? []).map {
            GuestApp(id: $0.app, name: $0.name, icon: $0.icon)
        }
        let index = write(apps, for: machine, icons: files.icons(in: machine.bundle))
        return !index.launchers.isEmpty && index.launchers.allSatisfy { $0.build == build }
    }

    @discardableResult
    private func write(_ apps: [GuestApp], for machine: LauncherMachine, icons: Set<String>) -> LauncherIndex {
        let folder = LauncherNaming.folderName(machineName: machine.name)
        var index = files.index(in: machine.bundle) ?? LauncherIndex(folder: folder, launchers: [])
        if index.folder != folder {
            if index.launchers.isEmpty || files.moveFolder(index.folder, to: folder) {
                index.folder = folder
            } else {
                // A folder osmatesd could not move is written anew under the machine's name.
                files.removeLaunchers(of: machine.id, folder: index.folder)
                index = LauncherIndex(folder: folder, launchers: [])
            }
        }
        let plan = LauncherPlan(machine: machine.id, apps: apps, current: index.launchers, icons: icons, build: build)
        let listedIcons = Set(apps.map(\.icon))
        guard !plan.isEmpty else {
            files.keepIcons(listedIcons.union(index.launchers.map(\.icon)), in: machine.bundle)
            return index
        }
        // A file a launcher leaves goes first, as a new launcher may take its name.
        for file in plan.removals + plan.writes.compactMap(\.replacing) {
            files.remove(file: file, folder: folder)
        }
        let before = Dictionary(index.launchers.map { ($0.app, $0) }) { first, _ in first }
        var records: [String: LauncherRecord] = Dictionary(plan.kept.map { ($0.app, $0) }) { first, _ in first }
        for write in plan.writes {
            guard let pixels = files.icon(write.app.icon, in: machine.bundle) else { continue }
            let launcher = LauncherBundle(
                machine: machine.id, app: write.app, identifier: write.identifier, folder: folder, file: write.file,
                build: build, pixels: pixels)
            do {
                let hash = try files.write(launcher)
                records[write.app.id] = LauncherRecord(
                    app: write.app.id, name: write.app.name, file: write.file, identifier: write.identifier,
                    codeDirectoryHash: hash, build: build, icon: write.app.icon)
            } catch {
                log("A launcher of \(machine.name) was not written: \(error)")
                // One written over in place keeps its earlier copy, which the write leaves when it fails.
                if write.replacing == nil, let earlier = before[write.app.id], earlier.file == write.file {
                    records[write.app.id] = earlier
                }
            }
        }
        var seen = Set<String>()
        index.launchers = apps.compactMap { app in seen.insert(app.id).inserted ? records[app.id] : nil }
        save(index, of: machine)
        files.keepIcons(listedIcons.union(index.launchers.map(\.icon)), in: machine.bundle)
        return index
    }

    private func remove(_ machine: LauncherMachine) {
        let index = files.index(in: machine.bundle)
        files.removeLaunchers(
            of: machine.id, folder: index?.folder ?? LauncherNaming.folderName(machineName: machine.name))
        if index != nil {
            save(nil, of: machine)
        }
        files.keepIcons([], in: machine.bundle)
    }

    private func save(_ index: LauncherIndex?, of machine: LauncherMachine) {
        do {
            try files.saveIndex(index, in: machine.bundle)
        } catch {
            log("The launchers of \(machine.name) were not recorded: \(error)")
        }
    }
}

// The library's machines, as osmatesd's launchers read them.
public struct LibraryLauncherMachines: LauncherMachines {
    let library: MachineLibrary

    public init(library: MachineLibrary) {
        self.library = library
    }

    public func launcherMachine(_ id: VirtualMachineID) async -> LauncherMachine? {
        guard let machine = await library.machine(id: id) else { return nil }
        return LauncherMachine(
            id: machine.id, name: machine.name, bundle: library.bundle(of: machine).url,
            launchersOn: machine.hasAppLaunchers)
    }
}
