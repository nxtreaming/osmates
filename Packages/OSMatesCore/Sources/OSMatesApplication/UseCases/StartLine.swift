import Foundation
import OSMatesDomain

// The macOS starts and installations that wait for one of the framework's two macOS places, first in, first out
// (ADR-0104). Nothing else waits: the edition sets no limit (ADR-0238). osmatesd keeps it in memory only, as it keeps
// jobs.
struct StartLine: Sendable {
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

    func entry(_ id: VirtualMachineID) -> Entry? {
        entries.first { $0.id == id }
    }

    // 1 for the first in line.
    func place(of id: VirtualMachineID) -> Int? {
        entries.firstIndex { $0.id == id }.map { $0 + 1 }
    }

    // Those in line, in order, but `excluded`.
    func waiting(besides excluded: VirtualMachineID?) -> [Entry] {
        entries.filter { $0.id != excluded }
    }

    // An entry already in line keeps its place. Returns its place.
    @discardableResult
    mutating func enqueue(_ entry: Entry) -> Int {
        if let index = entries.firstIndex(where: { $0.id == entry.id }) { return index + 1 }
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

    func wait(for id: VirtualMachineID, running: [String]) -> StartWait? {
        guard let place = place(of: id), let entry = entry(id) else { return nil }
        return StartWait(running: running, place: place, since: entry.since)
    }

    // The head, while a macOS place is free.
    func next(room: Int) -> Entry? {
        room > 0 ? head : nil
    }

    mutating func drain() -> [Entry] {
        defer { entries = [] }
        return entries
    }
}
