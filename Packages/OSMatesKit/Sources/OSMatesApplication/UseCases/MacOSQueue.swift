import Foundation
import OSMatesDomain

// The starts and installations of macOS machines that wait for one of the two that run to stop, first in, first out
// (ADR-0104). osmatesd keeps it in memory only, as it keeps jobs.
struct MacOSQueue: Sendable {
    enum Kind: Sendable, Equatable {
        // A library machine's start, a throwaway run's clone among them, which runs its whole start again at its turn.
        case start(StartOptions)
        // A creation's installation or set-up boot, which launches its worker at its turn.
        case installation
    }

    struct Entry: Sendable, Equatable {
        var id: VirtualMachineID
        var name: String
        var kind: Kind
        var since: Date

        init(id: VirtualMachineID, name: String, kind: Kind, since: Date = .now) {
            self.id = id
            self.name = name
            self.kind = kind
            self.since = since
        }
    }

    private(set) var entries: [Entry] = []

    var head: Entry? { entries.first }
    var isEmpty: Bool { entries.isEmpty }

    func contains(_ id: VirtualMachineID) -> Bool {
        entries.contains { $0.id == id }
    }

    func entry(_ id: VirtualMachineID) -> Entry? {
        entries.first { $0.id == id }
    }

    // 1 for the head.
    func place(of id: VirtualMachineID) -> Int? {
        entries.firstIndex { $0.id == id }.map { $0 + 1 }
    }

    // An entry already in line keeps its place.
    @discardableResult
    mutating func enqueue(_ entry: Entry) -> Int {
        if let place = place(of: entry.id) { return place }
        entries.append(entry)
        return entries.count
    }

    @discardableResult
    mutating func remove(_ id: VirtualMachineID) -> Entry? {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
        return entries.remove(at: index)
    }

    // A head the framework refused while one of osmatesd's machines holds a place waits at the front again.
    mutating func putBackFirst(_ entry: Entry) {
        remove(entry.id)
        entries.insert(entry, at: 0)
    }

    func wait(for id: VirtualMachineID, running: [String]) -> MacOSWait? {
        guard let place = place(of: id), let entry = entry(id) else { return nil }
        return MacOSWait(running: running, place: place, since: entry.since)
    }

    mutating func drain() -> [Entry] {
        defer { entries = [] }
        return entries
    }
}
