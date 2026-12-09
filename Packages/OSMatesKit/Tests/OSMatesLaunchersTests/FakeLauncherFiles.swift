import CryptoKit
import Foundation
import OSMatesDomain
import OSMatesLaunchers
import Synchronization

// Launchers in memory: what was written, removed, moved and opened, as LauncherStore would leave them on disk.
final class FakeLauncherFiles: LauncherFiles {
    struct State {
        var indexes: [URL: LauncherIndex] = [:]
        var icons: [URL: [String: Data]] = [:]
        var folders: [String: [String: LauncherBundle]] = [:]
        var writes: [LauncherBundle] = []
        var removed: [String] = []
        var opened: [String] = []
        var failing: Set<String> = []
    }

    let state = Mutex(State())

    var writes: [LauncherBundle] { state.withLock { $0.writes } }
    var folders: [String: [String: LauncherBundle]] { state.withLock { $0.folders } }
    var opened: [String] { state.withLock { $0.opened } }

    func files(in folder: String) -> Set<String> {
        Set(folders[folder]?.keys.map { $0 } ?? [])
    }

    func index(in bundle: URL) -> LauncherIndex? {
        state.withLock { $0.indexes[bundle] }
    }

    func saveIndex(_ index: LauncherIndex?, in bundle: URL) throws {
        state.withLock { $0.indexes[bundle] = index }
    }

    func icons(in bundle: URL) -> Set<String> {
        state.withLock { Set($0.icons[bundle, default: [:]].keys) }
    }

    func icon(_ hash: String, in bundle: URL) -> Data? {
        state.withLock { $0.icons[bundle]?[hash] }
    }

    func saveIcon(_ pixels: Data, hash: String, in bundle: URL) throws {
        state.withLock { $0.icons[bundle, default: [:]][hash] = pixels }
    }

    func keepIcons(_ hashes: Set<String>, in bundle: URL) {
        state.withLock { state in
            state.icons[bundle] = state.icons[bundle]?.filter { hashes.contains($0.key) }
        }
    }

    func write(_ launcher: LauncherBundle) throws -> String {
        try state.withLock { state in
            guard !state.failing.contains(launcher.file) else { throw LauncherWriteError.notSigned("refused") }
            state.writes.append(launcher)
            state.folders[launcher.folder, default: [:]][launcher.file] = launcher
        }
        let signed = Data((launcher.identifier + launcher.build + launcher.app.name + launcher.app.icon).utf8)
        return String(SHA256.hash(data: signed).hexText.prefix(40))
    }

    func remove(file: String, folder: String) {
        state.withLock { state in
            state.removed.append("\(folder)/\(file)")
            state.folders[folder]?[file] = nil
        }
    }

    func removeLaunchers(of machine: VirtualMachineID, folder: String) {
        state.withLock { state in
            state.folders[folder] = state.folders[folder]?.filter { $0.value.machine != machine }
            if state.folders[folder]?.isEmpty == true {
                state.folders[folder] = nil
            }
        }
    }

    func moveFolder(_ folder: String, to new: String) -> Bool {
        state.withLock { state in
            guard folder != new, let moved = state.folders[folder], state.folders[new] == nil else { return false }
            state.folders[folder] = nil
            state.folders[new] = moved
            return true
        }
    }

    func open(file: String, folder: String) async throws {
        state.withLock { $0.opened.append("\(folder)/\(file)") }
    }
}

final class FakeLauncherMachines: LauncherMachines {
    let machines: Mutex<[VirtualMachineID: LauncherMachine]>

    init(_ machines: [LauncherMachine]) {
        self.machines = Mutex(Dictionary(uniqueKeysWithValues: machines.map { ($0.id, $0) }))
    }

    func launcherMachine(_ id: VirtualMachineID) async -> LauncherMachine? {
        machines.withLock { $0[id] }
    }

    func change(_ id: VirtualMachineID, _ change: (inout LauncherMachine) -> Void) {
        machines.withLock { machines in
            if var machine = machines[id] {
                change(&machine)
                machines[id] = machine
            }
        }
    }
}

// An app with a solid icon of its own, whose hash is its pixels'.
struct TestApp {
    let app: GuestApp
    let pixels: Data

    init(_ id: String, name: String, shade: UInt8) {
        pixels = Data(repeating: shade, count: LauncherIcon.side * LauncherIcon.side * 4)
        app = GuestApp(id: id, name: name, icon: SHA256.hash(data: pixels).hexText)
    }
}
