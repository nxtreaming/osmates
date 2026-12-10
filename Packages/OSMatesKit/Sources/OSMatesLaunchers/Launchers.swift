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
    // Every machine of the library, so that each machine's launchers take a folder no other machine's are in.
    func launcherMachines() async -> [LauncherMachine]
}

// osmatesd's launchers of the guests' apps: what the workers report and open, and what follows each machine
// (ADR-0249 points 12 and 13). Writes run one at a time, inside the actor, as each file call is synchronous; the
// lookups a launcher's session and the worker make read the saved records outside it, so no write holds them up.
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
        let others = await machines.launcherMachines()
        let present = files.icons(in: machine.bundle)
        var asked = Set<String>()
        let wanted = listed.map(\.icon).filter { !present.contains($0) && asked.insert($0).inserted }
        let index = write(listed, for: machine, icons: present, others: others)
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
        let others = await machines.launcherMachines()
        guard pending[id] == apps else { return }
        pending[id] = nil
        write(apps, for: machine, icons: present, others: others)
    }

    public nonisolated func openLauncher(of app: String, on id: VirtualMachineID) async throws {
        guard let machine = await machines.launcherMachine(id), machine.launchersOn, let index = index(of: machine),
            let record = index.launchers.first(where: { $0.app == app })
        else { throw ServiceError.invalidInput("The app has no launcher.") }
        try await files.open(file: record.file, folder: index.folder)
    }

    public func machineRenamed(_ id: VirtualMachineID, from old: String, to new: String) async {
        guard let machine = await machines.launcherMachine(id) else { return }
        let others = await machines.launcherMachines()
        guard var index = index(of: machine) else { return }
        let folder = folder(for: machine, current: index.folder, others: others)
        guard index.folder != folder else { return }
        guard move(index.folder, to: folder, of: machine) else {
            log("The launchers of \(new) stay in \(index.folder): its new folder is taken.")
            return
        }
        index.folder = folder
        save(index, of: machine)
    }

    // The bundle has gone with its records, so the folders are found by the name and each launcher by its Info.plist.
    public func machineDeleted(_ id: VirtualMachineID, name: String) async {
        pending[id] = nil
        removeLaunchers(of: id, named: name)
    }

    public func launchersTurnedOff(_ id: VirtualMachineID, name: String) async {
        pending[id] = nil
        guard let machine = await machines.launcherMachine(id) else {
            removeLaunchers(of: id, named: name)
            return
        }
        remove(machine)
    }

    // The launcher a launcher's session names, by its machine's identifier and its app; nil for none.
    public nonisolated func record(machine: String, app: String) async -> LauncherRecord? {
        guard let id = VirtualMachineID(machine), let found = await machines.launcherMachine(id), found.launchersOn
        else { return nil }
        return index(of: found)?.launchers.first { $0.app == app }
    }

    // The records as osmatesd wrote them, which it saves whole: none while the folder they name is not a clean name.
    nonisolated func index(of machine: LauncherMachine) -> LauncherIndex? {
        files.index(in: machine.bundle)?.checked(for: machine.id)
    }

    // Every launcher of the machine again, for this osmatesd's build, from the names and icons it has; true once each is
    // of this build.
    public func rewrite(machine id: VirtualMachineID) async -> Bool {
        guard let machine = await machines.launcherMachine(id), machine.launchersOn else { return false }
        let others = await machines.launcherMachines()
        let apps = (index(of: machine)?.launchers ?? []).map { GuestApp(id: $0.app, name: $0.name, icon: $0.icon) }
        let index = write(apps, for: machine, icons: files.icons(in: machine.bundle), others: others)
        return !index.launchers.isEmpty && index.launchers.allSatisfy { $0.build == build }
    }

    // Synchronous from reading the other machines' folders to saving the records, so two machines never pick one.
    @discardableResult
    private func write(
        _ apps: [GuestApp], for machine: LauncherMachine, icons: Set<String>, others: [LauncherMachine]
    ) -> LauncherIndex {
        let current = index(of: machine)
        let folder = folder(for: machine, current: current?.folder, others: others)
        var index = current ?? LauncherIndex(folder: folder, launchers: [])
        if index.folder != folder {
            if index.launchers.isEmpty || move(index.folder, to: folder, of: machine) {
                index.folder = folder
            } else {
                // A folder osmatesd could not move is written anew under the machine's name.
                files.removeLaunchers(of: machine.id, folder: index.folder)
                index = LauncherIndex(folder: folder, launchers: [])
            }
        }
        let plan = LauncherPlan(
            machine: machine.id, apps: apps, current: index.launchers, icons: icons, build: build,
            taken: files.foreignFiles(in: folder, of: machine.id))
        let listedIcons = Set(apps.map(\.icon))
        guard !plan.isEmpty else {
            files.keepIcons(listedIcons.union(index.launchers.map(\.icon)), in: machine.bundle)
            return index
        }
        // A file a launcher leaves goes first, as a new launcher may take its name.
        for file in plan.removals + plan.writes.compactMap(\.replacing) {
            files.remove(file: file, folder: folder, of: machine.id)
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

    // The folder the machine keeps while it is still its name's and no other machine's launchers are in it; else its
    // name's, numbered past the other machines' folders.
    private nonisolated func folder(for machine: LauncherMachine, current: String?, others: [LauncherMachine])
        -> String
    {
        let taken = Set(others.filter { $0.id != machine.id }.compactMap { index(of: $0)?.folder })
        let folded = Set(taken.map { $0.folding(options: [.caseInsensitive], locale: nil) })
        if let current, LauncherNaming.isFolder(current, ofMachineNamed: machine.name),
            !folded.contains(current.folding(options: [.caseInsensitive], locale: nil))
        {
            return current
        }
        return LauncherNaming.folderName(machineName: machine.name, taken: taken)
    }

    // A folder that holds a bundle of anything else stays where it is.
    private func move(_ folder: String, to new: String, of machine: LauncherMachine) -> Bool {
        files.foreignFiles(in: folder, of: machine.id).isEmpty && files.moveFolder(folder, to: new)
    }

    private func remove(_ machine: LauncherMachine) {
        if let folder = index(of: machine)?.folder {
            files.removeLaunchers(of: machine.id, folder: folder)
        }
        removeLaunchers(of: machine.id, named: machine.name)
        save(nil, of: machine)
        files.keepIcons([], in: machine.bundle)
    }

    // In the folder of the machine's name and each numbered one, only the bundles whose Info.plist names the machine.
    private func removeLaunchers(of id: VirtualMachineID, named name: String) {
        for folder in files.folders() where LauncherNaming.isFolder(folder, ofMachineNamed: name) {
            files.removeLaunchers(of: id, folder: folder)
        }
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
        await library.machine(id: id).map(launcherMachine)
    }

    public func launcherMachines() async -> [LauncherMachine] {
        ((try? await library.machines()) ?? []).map(launcherMachine)
    }

    private func launcherMachine(_ machine: MachineConfiguration) -> LauncherMachine {
        LauncherMachine(
            id: machine.id, name: machine.name, bundle: library.bundle(of: machine).url,
            launchersOn: machine.hasAppLaunchers)
    }
}
