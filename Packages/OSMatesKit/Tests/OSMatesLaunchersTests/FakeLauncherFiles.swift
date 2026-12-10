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
        // Bundles in a folder that are no launcher of osmatesd's, by file name.
        var strangers: [String: Set<String>] = [:]
        var writes: [LauncherBundle] = []
        var removed: [String] = []
        var opened: [String] = []
        var failing: Set<String> = []
        var held = false
        var holding = false
    }

    let state = Mutex(State())
    // While `held`, a write waits here until the test lets it go.
    let gate = DispatchSemaphore(value: 0)

    var holding: Bool { state.withLock { $0.holding } }

    func letGo() {
        state.withLock { $0.held = false }
        gate.signal()
    }

    var writes: [LauncherBundle] { state.withLock { $0.writes } }
    var bundles: [String: [String: LauncherBundle]] { state.withLock { $0.folders } }
    var opened: [String] { state.withLock { $0.opened } }

    func files(in folder: String) -> Set<String> {
        Set(bundles[folder]?.keys.map { $0 } ?? [])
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
        let held = state.withLock { state in
            state.holding = state.held
            return state.held
        }
        if held {
            gate.wait()
            state.withLock { $0.holding = false }
        }
        try state.withLock { state in
            guard !state.failing.contains(launcher.file) else { throw LauncherWriteError.notSigned("refused") }
            let there = state.folders[launcher.folder]?[launcher.file]
            guard there.map({ $0.machine == launcher.machine }) ?? true,
                state.strangers[launcher.folder]?.contains(launcher.file) != true
            else { throw LauncherWriteError.taken(launcher.file) }
            state.writes.append(launcher)
            state.folders[launcher.folder, default: [:]][launcher.file] = launcher
        }
        let signed = Data((launcher.identifier + launcher.build + launcher.app.name + launcher.app.icon).utf8)
        return String(SHA256.hash(data: signed).hexText.prefix(40))
    }

    func remove(file: String, folder: String, of machine: VirtualMachineID) {
        state.withLock { state in
            guard state.folders[folder]?[file]?.machine == machine else { return }
            state.removed.append("\(folder)/\(file)")
            state.folders[folder]?[file] = nil
        }
    }

    func foreignFiles(in folder: String, of machine: VirtualMachineID) -> Set<String> {
        state.withLock { state in
            let others = state.folders[folder, default: [:]].filter { $0.value.machine != machine }.keys
            return state.strangers[folder, default: []].union(others)
        }
    }

    func folders() -> [String] {
        state.withLock { Array(Set($0.folders.keys).union($0.strangers.keys)) }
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
            guard folder != new, let moved = state.folders[folder], state.folders[new] == nil,
                state.strangers[new] == nil
            else { return false }
            state.folders[folder] = nil
            state.folders[new] = moved
            state.strangers[new] = state.strangers.removeValue(forKey: folder)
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

    func launcherMachines() async -> [LauncherMachine] {
        machines.withLock { Array($0.values) }
    }

    func add(_ machine: LauncherMachine) {
        machines.withLock { $0[machine.id] = machine }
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
