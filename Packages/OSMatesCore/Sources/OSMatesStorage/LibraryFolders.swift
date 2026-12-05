import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization
import os

// The libraries osmatesd keeps (ADR-0159): the startup volume's, in Application Support, and the `OSMates Machines`
// folder at the root of each other volume a machine was made on or moved to, which a bookmark finds wherever macOS
// mounts the volume. `.volumes.json` in the startup library records each, with its machines as last listed, which the
// listing shows offline while the volume is not attached.
final class LibraryFolders: Sendable {
    struct Record: Codable, Hashable, Sendable {
        var volume: String
        var name: String
        var canLeaveTheMac: Bool
        var bookmark: Data
        // Where it was last attached.
        var path: String
        var machines: [MachineConfiguration]
    }

    struct Registry: Codable, Hashable, Sendable {
        var libraries: [Record] = []
    }

    // A library attached now; the startup volume's has no record.
    struct Library: Hashable, Sendable {
        var url: URL
        var volume: HostVolume?
    }

    private struct State {
        var registry: Registry?
        // Each library machine's and creation's library, as the last listing found it or as a creation, a clone or a
        // move put it.
        var places: [VirtualMachineID: URL] = [:]
        // The machines the last listing found, by library.
        var listed: [VirtualMachineID: URL] = [:]
        // Other volumes' libraries attached at the last look, by volume.
        var attached: [String: URL] = [:]
        // When a look last found each other volume's library missing, and the libraries that came back since, with
        // that time: what an earlier osmatesd or a cut operation left there was born before it.
        var missingAt: [String: Date] = [:]
        var returned: [(library: URL, missingAt: Date)] = []
        var looked = false
    }

    static let registryName = ".volumes.json"
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "storage")

    let startup: URL
    private let host: any HostVolumes
    private let state = Mutex(State())

    init(startup: URL, host: any HostVolumes) {
        self.startup = startup
        self.host = host
    }

    var registryFile: URL {
        startup.appending(path: Self.registryName)
    }

    // MARK: - Libraries

    // The startup volume's first, then each other volume's that is attached, in the order they were added. A record
    // whose bookmark resolves onto another volume than its own stays offline: a volume of the same name is not it. A
    // stale bookmark, or one that found the folder elsewhere, is made again from where it is now.
    func libraries() -> [Library] {
        var registry = registry()
        var libraries = [Library(url: startup, volume: startupVolume())]
        var attached: [String: URL] = [:]
        var changed = false
        let now = Date()
        for index in registry.libraries.indices {
            let record = registry.libraries[index]
            guard let resolved = host.resolve(record.bookmark), let volume = host.volume(holding: resolved.url),
                volume.id == record.volume
            else {
                state.withLock { state in
                    if state.missingAt[record.volume] == nil {
                        state.missingAt[record.volume] = now
                    }
                }
                continue
            }
            let url = resolved.url
            attached[record.volume] = url
            state.withLock { state in
                if let missing = state.missingAt.removeValue(forKey: record.volume), state.looked {
                    state.returned.append((url, missing))
                }
            }
            libraries.append(Library(url: url, volume: volume))
            if url.path != record.path {
                // Places of its machines move with it, as when macOS mounts it as "Samsung T7 1".
                state.withLock { state in
                    for (id, place) in state.places where place.path == record.path {
                        state.places[id] = url
                    }
                }
            }
            if resolved.isStale || url.path != record.path {
                do {
                    registry.libraries[index].bookmark = try host.bookmark(of: url)
                } catch {
                    Self.logger.error(
                        "Bookmarking \(url.path, privacy: .public): \(String(describing: error), privacy: .public)")
                }
            }
            registry.libraries[index].name = volume.name
            registry.libraries[index].canLeaveTheMac = volume.canLeaveTheMac
            registry.libraries[index].path = url.path
            if registry.libraries[index] != record {
                changed = true
            }
        }
        state.withLock { state in
            state.attached = attached
            state.looked = true
        }
        if changed {
            save(registry)
        }
        return libraries
    }

    // The libraries that came back since the last call, with when a look last found each missing.
    func takeReturned() -> [(library: URL, missingAt: Date)] {
        state.withLock { state in
            defer { state.returned = [] }
            return state.returned
        }
    }

    // Every other library, where it is attached now or was last.
    func knownOthers() -> [URL] {
        let attached = state.withLock { $0.attached }
        return registry().libraries.map { attached[$0.volume] ?? URL(filePath: $0.path, directoryHint: .isDirectory) }
    }

    // The other libraries attached at the last look, for the trash.
    var attachedOthers: [URL] {
        state.withLock { Array($0.attached.values) }
    }

    // The volume of the startup library's nearest existing folder.
    func startupVolume() -> HostVolume? {
        var folder = startup
        while !FileManager.default.fileExists(atPath: folder.path), folder.pathComponents.count > 1 {
            folder = folder.deletingLastPathComponent()
        }
        return host.volume(holding: folder)
    }

    // The library on the volume, by its UUID; the startup volume's for nil or its own UUID. Another volume's is made at
    // its root when `making`, and only there: never a folder whose parent is missing, as a volume that went leaves.
    func library(on volume: String?, making: Bool) throws -> URL {
        guard let volume, volume != startupVolume()?.id else { return startup }
        guard let attached = host.attached().first(where: { $0.id == volume }) else {
            let record = registry().libraries.first { $0.volume == volume }
            guard let record else { throw VolumeProblem.noSuchVolume(volume) }
            throw VolumeProblem.volume(.notAttached, volume: record.name, format: nil)
        }
        if let refusal = attached.refusal {
            throw VolumeProblem.volume(refusal, volume: attached.name, format: attached.format)
        }
        let url = attached.url.appending(path: MachineVolume.libraryFolderName, directoryHint: .isDirectory)
        if !FileManager.default.fileExists(atPath: url.path) {
            guard making else { return url }
            do {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            } catch {
                throw StorageError.writeFailed(url.path, error.localizedDescription)
            }
        }
        try register(url, on: attached)
        return url
    }

    private func register(_ url: URL, on volume: HostVolume) throws {
        var registry = registry()
        let bookmark = try host.bookmark(of: url)
        if let index = registry.libraries.firstIndex(where: { $0.volume == volume.id }) {
            guard
                registry.libraries[index].bookmark != bookmark || registry.libraries[index].name != volume.name
                    || registry.libraries[index].path != url.path
            else {
                state.withLock { $0.attached[volume.id] = url }
                return
            }
            registry.libraries[index].bookmark = bookmark
            registry.libraries[index].name = volume.name
            registry.libraries[index].canLeaveTheMac = volume.canLeaveTheMac
            registry.libraries[index].path = url.path
        } else {
            registry.libraries.append(
                Record(
                    volume: volume.id, name: volume.name, canLeaveTheMac: volume.canLeaveTheMac, bookmark: bookmark,
                    path: url.path, machines: []))
        }
        state.withLock { $0.attached[volume.id] = url }
        save(registry)
    }

    // MARK: - Places

    // Where a machine's bundle or staging bundle is: where it was last found or put, else the library whose record
    // lists it, attached or not, else the startup volume's. A machine on a volume that went keeps its old path, which
    // leads nowhere, never into the startup volume's library.
    func library(of id: VirtualMachineID) -> URL {
        if let place = state.withLock({ $0.places[id] }) { return place }
        let registry = registry()
        guard let record = registry.libraries.first(where: { $0.machines.contains { $0.id == id } }) else {
            return startup
        }
        return state.withLock { $0.attached[record.volume] } ?? URL(filePath: record.path, directoryHint: .isDirectory)
    }

    func place(_ id: VirtualMachineID, in library: URL) {
        state.withLock { $0.places[id] = library }
    }

    func forget(_ id: VirtualMachineID) {
        state.withLock { $0.places[id] = nil }
    }

    func setPlaces(_ places: [VirtualMachineID: URL]) {
        state.withLock { state in
            state.places.merge(places) { _, new in new }
        }
    }

    // A listing's machines, which the volumes count.
    func setListed(_ places: [VirtualMachineID: URL]) {
        state.withLock { state in
            state.places.merge(places) { _, new in new }
            state.listed = places
        }
    }

    func listedPlaces() -> [VirtualMachineID: URL] {
        state.withLock { $0.listed }
    }

    // The library whose record lists the machine, when that is another volume's.
    func recordedVolume(of id: VirtualMachineID) -> String? {
        registry().libraries.first { $0.machines.contains { $0.id == id } }?.volume
    }

    // MARK: - What each volume holds

    // Each attached library's machines as just listed; the records of the others stay as they were.
    func remember(_ listed: [URL: [MachineConfiguration]]) {
        var registry = registry()
        let attached = state.withLock { $0.attached }
        var changed = false
        for index in registry.libraries.indices {
            guard let url = attached[registry.libraries[index].volume] else { continue }
            let machines = (listed[url] ?? []).sorted { $0.id.description < $1.id.description }
            if machines != registry.libraries[index].machines {
                registry.libraries[index].machines = machines
                changed = true
            }
        }
        if changed {
            save(registry)
        }
    }

    // Moves the machine's record to the volume's library before its bundle goes there, so that a move cut after its
    // rename finds the machine where the move put it (ADR-0159).
    func record(_ machine: MachineConfiguration, onVolume volume: String?) {
        var registry = registry()
        for index in registry.libraries.indices {
            registry.libraries[index].machines.removeAll { $0.id == machine.id }
            if registry.libraries[index].volume == volume {
                registry.libraries[index].machines.append(machine)
            }
        }
        save(registry)
    }

    func offline() -> [OfflineMachine] {
        let attached = state.withLock { $0.attached }
        return registry().libraries.filter { attached[$0.volume] == nil }.flatMap { record in
            record.machines.map { OfflineMachine(configuration: $0, volume: record.name, volumeID: record.volume) }
        }
    }

    // From what the last look found, without asking the Mac again: a listing reads each machine's.
    func volume(ofLibrary library: URL) -> MachineVolume? {
        if library == startup {
            return startupVolume().map {
                MachineVolume(id: $0.id, name: $0.name, isStartup: true, canLeaveTheMac: false, format: $0.format)
            }
        }
        let attached = state.withLock { $0.attached }
        let records = registry().libraries
        if let volume = attached.first(where: { $0.value == library })?.key,
            let record = records.first(where: { $0.volume == volume })
        {
            return MachineVolume(id: record.volume, name: record.name, canLeaveTheMac: record.canLeaveTheMac)
        }
        guard let record = records.first(where: { URL(filePath: $0.path, directoryHint: .isDirectory) == library })
        else { return nil }
        return MachineVolume(
            id: record.volume, name: record.name, isAttached: false, canLeaveTheMac: record.canLeaveTheMac,
            format: nil, refusal: .notAttached)
    }

    // The startup volume, every other attached volume, then the volumes of libraries that are not attached.
    func volumes(counting places: [VirtualMachineID: URL]) -> [MachineVolume] {
        let registry = registry()
        let startupVolume = startupVolume()
        let attachedLibraries = state.withLock { $0.attached }
        func count(_ library: URL) -> Int {
            places.values.filter { $0 == library }.count
        }
        var volumes: [MachineVolume] = []
        if let startupVolume {
            volumes.append(
                MachineVolume(
                    id: startupVolume.id, name: startupVolume.name, isStartup: true, canLeaveTheMac: false,
                    format: startupVolume.format, machines: count(startup)))
        }
        for volume in host.attached() where volume.id != startupVolume?.id {
            volumes.append(
                MachineVolume(
                    id: volume.id, name: volume.name, canLeaveTheMac: volume.canLeaveTheMac, format: volume.format,
                    refusal: volume.refusal, machines: attachedLibraries[volume.id].map(count) ?? 0))
        }
        let listed = Set(volumes.map(\.id))
        for record in registry.libraries where !listed.contains(record.volume) {
            volumes.append(
                MachineVolume(
                    id: record.volume, name: record.name, isAttached: false, canLeaveTheMac: record.canLeaveTheMac,
                    format: nil, refusal: .notAttached, machines: record.machines.count))
        }
        return volumes
    }

    // MARK: - The file

    // One that cannot be read goes aside before anything is saved, so that the next save replaces no other library's
    // record unseen.
    func registry() -> Registry {
        if let registry = state.withLock({ $0.registry }) { return registry }
        var registry = Registry()
        if FileManager.default.fileExists(atPath: registryFile.path) {
            do {
                registry = try JSONDecoder().decode(Registry.self, from: Self.migrated(Data(contentsOf: registryFile)))
            } catch {
                let aside = unreadableRegistryFile
                Self.logger.error(
                    "Kept \(aside.path, privacy: .public) unread: \(String(describing: error), privacy: .public)")
                try? FileManager.default.removeItem(at: aside)
                try? FileManager.default.moveItem(at: registryFile, to: aside)
            }
        }
        state.withLock { $0.registry = registry }
        return registry
    }

    // Each library's machines as the current configuration version has them; the file is written as that at its next
    // save (ADR-0235).
    static func migrated(_ data: Data) throws -> Data {
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let libraries = object["libraries"] as? [[String: Any]]
        else { return data }
        object["libraries"] = try libraries.map { library in
            var library = library
            try MachineConfigurationMigration.migrate(machinesIn: &library, key: "machines")
            return library
        }
        return try JSONSerialization.data(withJSONObject: object)
    }

    var unreadableRegistryFile: URL {
        startup.appending(path: Self.registryName + ".unreadable")
    }

    // Only osmatesd writes it, whole.
    private func save(_ registry: Registry) {
        state.withLock { $0.registry = registry }
        do {
            try FileManager.default.createDirectory(at: startup, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(registry).write(to: registryFile, options: .atomic)
        } catch {
            Self.logger.error(
                "Writing \(self.registryFile.path, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }
}
