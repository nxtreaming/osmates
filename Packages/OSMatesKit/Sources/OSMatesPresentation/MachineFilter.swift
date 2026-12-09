import Foundation
import OSMatesApplication
import OSMatesDomain

// The machines a Machine picker knows: the library's in their order, then those only osmatesd or the audit trail
// names, deleted machines and throwaway clones among them. Permissions and Credentials list them all; Activity lists
// the library's and knows the loaded rows' for its choice (ADR-0098, ADR-0107 point 7).
public struct MachineFilter: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case library
        case deleted
        case temporary
        // Neither in the library nor deleted, as a spec-file machine that ran.
        case elsewhere
    }

    public struct Machine: Hashable, Sendable, Identifiable {
        public var id: VirtualMachineID
        // The name it has now first, then those the trail recorded for it.
        public var names: [String]
        public var kind: Kind

        public init(id: VirtualMachineID, names: [String], kind: Kind) {
            self.id = id
            self.names = names
            self.kind = kind
        }

        public var name: String {
            names.first ?? id.description
        }
    }

    public enum Choice: Hashable, Sendable, Identifiable {
        case all
        case machine(Machine)
        // A machine the trail names but never identified, as a request for one that did not exist.
        case named(String)

        public var id: VirtualMachineID? {
            if case .machine(let machine) = self { machine.id } else { nil }
        }
    }

    // The picker's groups after All Machines, in their order, without an empty one.
    public struct Section: Hashable, Sendable {
        public var kind: Kind
        public var machines: [Machine]
    }

    public let choices: [Choice]
    public let sections: [Section]
    private let byID: [VirtualMachineID: Machine]
    // A name's first machine, by its place among the choices.
    private let byName: [String: (index: Int, machine: Machine)]

    public init(library: [(id: VirtualMachineID, name: String)], audited: [AuditedMachine]) {
        let trail = audited.map { machine in
            let kind: Kind =
                if machine.deleted != nil {
                    .deleted
                } else if machine.isEphemeral {
                    .temporary
                } else {
                    .elsewhere
                }
            return Machine(id: machine.id, names: machine.names, kind: kind)
        }
        self.init(library: library, trail: trail)
    }

    // `trail` holds the machines the trail names, each with the names it had and what became of it.
    public init(library: [(id: VirtualMachineID, name: String)], trail: [Machine]) {
        let known = Dictionary(trail.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let inLibrary = Set(library.map(\.id))
        let kept = MachineOrder.sorted(library, name: \.name, id: \.id).map { machine in
            let earlier = known[machine.id]?.names.filter { $0 != machine.name } ?? []
            return Machine(id: machine.id, names: [machine.name] + earlier, kind: .library)
        }
        let others = MachineOrder.sorted(trail.filter { !inLibrary.contains($0.id) }, name: \.name, id: \.id)
        let machines = kept + others
        choices = [.all] + machines.map(Choice.machine)
        let kinds: [Kind] = [.library, .temporary, .elsewhere, .deleted]
        sections = kinds.map { kind in Section(kind: kind, machines: machines.filter { $0.kind == kind }) }
            .filter { !$0.machines.isEmpty }
        byID = Dictionary(machines.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var byName: [String: (index: Int, machine: Machine)] = [:]
        for (index, machine) in machines.enumerated() {
            for name in machine.names where byName[name] == nil {
                byName[name] = (index, machine)
            }
        }
        self.byName = byName
    }

    // A machine no longer listed is shown by its identifier, so a filter on it stays until the person changes it.
    public func choice(for id: VirtualMachineID?) -> Choice {
        guard let id else { return .all }
        return byID[id].map(Choice.machine) ?? .machine(Machine(id: id, names: [], kind: .elsewhere))
    }

    public func lists(_ id: VirtualMachineID) -> Bool {
        byID[id] != nil
    }

    // The first machine the picker lists that had one of these names.
    public func machine(named names: some Sequence<String>) -> Machine? {
        names.compactMap { byName[$0] }.min { $0.index < $1.index }?.machine
    }

    public static func == (first: MachineFilter, second: MachineFilter) -> Bool {
        first.choices == second.choices
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(choices)
    }
}
