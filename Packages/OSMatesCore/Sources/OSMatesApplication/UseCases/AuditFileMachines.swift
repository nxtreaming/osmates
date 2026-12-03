import Foundation
import OSMatesDomain

// One file's machines, as reading its lines finds them; a fold over the files in seq order gives what reading every
// line of the trail would (ADR-0098 point 10).
public struct AuditFileMachines: Codable, Hashable, Sendable {
    struct Created: Codable, Hashable, Sendable {
        var seq: UInt64
        var time: String
        var origin: String?
        var isEphemeral: Bool
        var creator: String?
    }

    struct Deleted: Codable, Hashable, Sendable {
        var seq: UInt64
        var time: String
    }

    struct Machine: Codable, Hashable, Sendable {
        var names: [String] = []
        var records = 0
        var created: Created?
        var deleted: Deleted?

        mutating func take(_ record: AuditRecord) {
            records += 1
            if let name = record.machine?.name, !names.contains(name) {
                names.append(name)
            }
            guard record.type == .event else { return }
            switch record.op {
            case "created":
                created = Created(
                    seq: record.seq, time: record.time, origin: record.detail["origin"]?.string,
                    isEphemeral: record.detail["ephemeral"]?.bool ?? false, creator: record.detail["creator"]?.string)
            case "deleted":
                deleted = Deleted(seq: record.seq, time: record.time)
            default:
                break
            }
        }

        // A later file's lines come after this one's.
        mutating func merge(_ later: Machine) {
            records += later.records
            for name in later.names where !names.contains(name) {
                names.append(name)
            }
            if let created = later.created, created.seq > self.created?.seq ?? 0 {
                self.created = created
            }
            if let deleted = later.deleted, deleted.seq > self.deleted?.seq ?? 0 {
                self.deleted = deleted
            }
        }
    }

    // The file's length and last hash when it was read or closed, which a saved summary must still match.
    public var size: UInt64?
    public var lastHash: String?
    var identified: [VirtualMachineID: Machine] = [:]
    // Lines that named only a name no earlier line of the file gave an identifier: the files before say which machine.
    var named: [String: Machine] = [:]
    // Each name a line of the file gave an identifier, with the last such identifier.
    var ids: [String: VirtualMachineID] = [:]

    public init() {}

    // Every line of a file that is no longer written.
    public init(lines data: Data) {
        self.init()
        size = UInt64(data.count)
        for line in AuditLine.lines(of: data).lines {
            guard case .success(let parsed) = AuditLine.parse(line) else { continue }
            add(parsed.record)
            lastHash = parsed.hash
        }
    }

    public mutating func add(_ record: AuditRecord) {
        guard let machine = record.machine else { return }
        if let id = machine.id ?? machine.name.flatMap({ ids[$0] }) {
            identified[id, default: Machine()].take(record)
            if let name = machine.name {
                ids[name] = id
            }
        } else if let name = machine.name {
            named[name, default: Machine()].take(record)
        }
    }

    // A record without an identifier takes the one an earlier record gave its name; one that no record gave it is no
    // machine's.
    public static func machines(_ files: [AuditFileMachines]) -> [AuditedMachine] {
        var machines: [VirtualMachineID: Machine] = [:]
        var ids: [String: VirtualMachineID] = [:]
        for file in files {
            for (name, machine) in file.named {
                guard let id = ids[name] else { continue }
                machines[id, default: Machine()].merge(machine)
            }
            for (id, machine) in file.identified {
                machines[id, default: Machine()].merge(machine)
            }
            ids.merge(file.ids) { _, last in last }
        }
        return machines.map { id, machine in
            let created = machine.created
            let deleted = machine.deleted.flatMap { deleted in deleted.seq > created?.seq ?? 0 ? deleted : nil }
            return AuditedMachine(
                id: id, names: machine.names, origin: created?.origin, isEphemeral: created?.isEphemeral ?? false,
                creator: created?.creator, created: created?.time, deleted: deleted?.time, records: machine.records)
        }
        .sorted { ($0.created ?? "", $0.id.description) < ($1.created ?? "", $1.id.description) }
    }
}
