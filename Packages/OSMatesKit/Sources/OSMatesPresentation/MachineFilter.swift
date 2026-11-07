import Foundation
import OSMatesApplication
import OSMatesDomain

// The machine picker Permissions, Activity and Recordings share: every machine, the library's machines in their order,
// then the ones only the audit trail still knows, deleted machines and throwaway clones among them (ADR-0098,
// ADR-0107).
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

    public let choices: [Choice]

    public init(library: [(id: VirtualMachineID, name: String)], audited: [AuditedMachine]) {
        let trail = Dictionary(audited.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let inLibrary = Set(library.map(\.id))
        let kept = MachineOrder.sorted(library, name: \.name, id: \.id).map { machine in
            let earlier = trail[machine.id]?.names.filter { $0 != machine.name } ?? []
            return Machine(id: machine.id, names: [machine.name] + earlier, kind: .library)
        }
        let others = audited.filter { !inLibrary.contains($0.id) }.map { machine in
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
        choices = [.all] + (kept + MachineOrder.sorted(others, name: \.name, id: \.id)).map(Choice.machine)
    }

    // A machine no longer listed is shown by its identifier, so a filter on it stays until the person changes it.
    public func choice(for id: VirtualMachineID?) -> Choice {
        guard let id else { return .all }
        return choices.first { $0.id == id }
            ?? .machine(Machine(id: id, names: [], kind: .elsewhere))
    }
}
