import Foundation
import OSMatesDomain

// The starts and installations that wait for a place: the edition's, which every machine needs while the edition has
// a limit, and one of the framework's two for a macOS machine (ADR-0104, ADR-0164). An entry goes once every limit it
// needs has room, so the line is first in, first out within each limit, and a start that waits for a macOS place holds
// back no Linux start behind it. osmatesd keeps it in memory only, as it keeps jobs.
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
        var isMacOS: Bool
        // The limit it waited for when the line last looked, which its wait names.
        var waitsFor: StartLimit
        var since: Date

        init(
            id: VirtualMachineID, name: String, kind: Kind, isMacOS: Bool, waitsFor: StartLimit? = nil,
            since: Date = .now
        ) {
            self.id = id
            self.name = name
            self.kind = kind
            self.isMacOS = isMacOS
            self.waitsFor = waitsFor ?? (isMacOS ? .macOS : .edition)
            self.since = since
        }

        func needs(_ limit: StartLimit) -> Bool {
            limit == .edition || isMacOS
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

    // 1 for the first of those that need `limit`.
    func place(of id: VirtualMachineID, in limit: StartLimit) -> Int? {
        guard let index = entries.firstIndex(where: { $0.id == id }), entries[index].needs(limit) else { return nil }
        return entries[..<index].count { $0.needs(limit) } + 1
    }

    // Those that need `limit`, in order, but `excluded`.
    func waiting(for limit: StartLimit, besides excluded: VirtualMachineID?) -> [Entry] {
        entries.filter { $0.id != excluded && $0.needs(limit) }
    }

    // An entry already in line keeps its place. Returns its place in the whole line.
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

    func wait(for id: VirtualMachineID, in limit: StartLimit, running: [String]) -> StartWait? {
        guard let place = place(of: id, in: limit), let entry = entry(id) else { return nil }
        return StartWait(limit: limit, running: running, place: place, since: entry.since)
    }

    // The first entry whose every limit has room; a limit `room` leaves out has no bound.
    func next(room: [StartLimit: Int]) -> Entry? {
        entries.first { entry in StartLimit.allCases.allSatisfy { !entry.needs($0) || (room[$0] ?? 1) > 0 } }
    }

    // Each entry waits for the first limit the entries before it leave no room in, the framework's first.
    mutating func noteWaits(room: [StartLimit: Int]) {
        var left = room
        for index in entries.indices {
            let entry = entries[index]
            if let full = StartLimit.allCases.first(where: { entry.needs($0) && (left[$0] ?? 1) <= 0 }) {
                entries[index].waitsFor = full
                continue
            }
            for limit in StartLimit.allCases where entry.needs(limit) {
                left[limit] = left[limit].map { $0 - 1 }
            }
        }
    }

    mutating func drain() -> [Entry] {
        defer { entries = [] }
        return entries
    }
}
