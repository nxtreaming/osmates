import Foundation

// An export of the audit trail, for an organization's own store (ADR-0196): JSON Lines, its header first, then the
// trail's lines as they are stored, so each verifies by its own hash and the one before by `prev`, and its end last.
public enum AuditExport {
    public static let prefix = "osmates-audit-"
    public static let suffix = ".jsonl"
    // Beside the file it becomes, until the export ends; never one a collector takes.
    public static let partialSuffix = ".partial"

    // `osmates-audit-2026-11-13T03-00-00Z.jsonl`: a name's order is its time's, and no volume refuses it.
    public static func name(at date: Date) -> String {
        prefix + date.formatted(Date.ISO8601FormatStyle()).replacingOccurrences(of: ":", with: "-") + suffix
    }

    // A name `name(at:)` gives, also with a `-2` a second export in the same second takes.
    public static func isExport(_ name: String) -> Bool {
        guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { return false }
        let stamp = name.dropFirst(prefix.count).dropLast(suffix.count)
        return stamp.utf8.count >= 20 && stamp.utf8.allSatisfy { $0 < 0x80 && $0 != UInt8(ascii: "/") }
    }

    // Oldest first: by the time in the name, then by the number a later export of the same second took, which plain
    // text order puts before the first.
    public static func ordered(_ names: [String]) -> [String] {
        func key(_ name: String) -> (String, Int) {
            let stamp = name.dropFirst(prefix.count).dropLast(suffix.count)
            if let dash = stamp.lastIndex(of: "-"), stamp[..<dash].hasSuffix("Z"),
                let number = Int(stamp[stamp.index(after: dash)...])
            {
                return (String(stamp[..<dash]), number)
            }
            return (String(stamp), 1)
        }
        return names.sorted { key($0) < key($1) }
    }

    public static func isPartial(_ name: String) -> Bool {
        name.hasPrefix("." + prefix) && name.hasSuffix(suffix + partialSuffix)
    }

    public static func partialName(of name: String) -> String {
        "." + name + partialSuffix
    }

    // The schema of its lines, at the API's major (ADR-0130 point 3).
    public static func schema(forVersion version: String) -> String {
        let major = version.split(separator: ".").first.map(String.init) ?? "0"
        return "https://osmates.com/schemas/\(major.isASCIIDigits() ? major : "0")/files/audit-export.json"
    }

    // A header or an end as a line: sorted keys, slashes unescaped, line separators escaped, as the trail writes.
    public static func line(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var line = GuestText.escapedJSON(try encoder.encode(value))
        line.append(0x0A)
        return line
    }
}

// The export's first line: what it holds and how it was asked for.
public struct AuditExportHeader: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        case export
    }

    public var type: Kind
    // The URL of the schema of its lines, which names the API's major.
    public var schema: String
    // RFC 3339 in UTC with milliseconds, as the trail's `time`.
    public var exported: String
    // The range: from the first record at or after `since`, or after `after`, up to the first record past `until`.
    public var since: String?
    public var until: String
    // The seq of the last record the export before this one held, which this one goes on from.
    public var after: UInt64?
    // Filters as given: a machine's name or identifier, and an agent's client by name. Without them, every record of
    // the range is here, in order.
    public var machine: String?
    public var client: String?
    // The OSMates that wrote it.
    public var version: String

    public init(
        exported: Date, since: Date?, until: Date, after: UInt64? = nil, machine: String? = nil, client: String? = nil,
        version: String
    ) {
        type = .export
        schema = AuditExport.schema(forVersion: version)
        self.exported = AuditRecord.time(exported)
        self.since = since.map(AuditRecord.time)
        self.until = AuditRecord.time(until)
        self.after = after
        self.machine = machine
        self.client = client
        self.version = version
    }

    public var isFiltered: Bool {
        machine != nil || client != nil
    }
}

// A seq and the hash of its record: where a chain ends and the next export goes on.
public struct AuditChainPoint: Codable, Hashable, Sendable {
    public var seq: UInt64
    public var hash: String

    public init(seq: UInt64, hash: String) {
        self.seq = seq
        self.hash = hash
    }
}

public struct AuditSeqRange: Codable, Hashable, Sendable {
    public var first: UInt64
    public var last: UInt64

    public init(first: UInt64, last: UInt64) {
        self.first = first
        self.last = last
    }

    public init(_ range: ClosedRange<UInt64>) {
        self.init(first: range.lowerBound, last: range.upperBound)
    }

    public var range: ClosedRange<UInt64> {
        first...max(first, last)
    }
}

// What the chain check found over the records of the range, which a filter may have left out of the export.
public struct AuditChainSummary: Codable, Hashable, Sendable {
    // Lines read, records or not.
    public var checked: Int
    public var first: UInt64?
    public var last: UInt64?
    // The first record's `prev`: the hash of the record before the range.
    public var prev: String?
    // The last record's hash, which the next range's first record records as its `prev`.
    public var hash: String?
    public var problems: Int
    // The first line, in the order read, whose check failed.
    public var problem: AuditProblem?
    // Records retention removed, as a `prune` record of the range names them: no problem.
    public var pruned: [AuditSeqRange]?

    public init(
        checked: Int = 0, first: UInt64? = nil, last: UInt64? = nil, prev: String? = nil, hash: String? = nil,
        problems: Int = 0, problem: AuditProblem? = nil, pruned: [AuditSeqRange]? = nil
    ) {
        self.checked = checked
        self.first = first
        self.last = last
        self.prev = prev
        self.hash = hash
        self.problems = problems
        self.problem = problem
        self.pruned = pruned
    }

    public var end: AuditChainPoint? {
        guard let last, let hash else { return nil }
        return AuditChainPoint(seq: last, hash: hash)
    }
}

// The export's last line: how many records it holds and what the chain check found. An export without it was cut short.
public struct AuditExportEnd: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        case exportEnd
    }

    public var type: Kind
    public var records: Int
    public var chain: AuditChainSummary

    public init(records: Int, chain: AuditChainSummary) {
        type = .exportEnd
        self.records = records
        self.chain = chain
    }
}

// A line of an export, which only the schema and a reader name: a trail's line is written as the trail stored it.
public enum AuditExportLine: Decodable, Hashable, Sendable {
    case header(AuditExportHeader)
    case record(AuditTrailLine)
    case end(AuditExportEnd)

    private enum CodingKeys: String, CodingKey {
        case type
    }

    public init(from decoder: any Decoder) throws {
        let type = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(String.self, forKey: .type)
        switch type {
        case AuditExportHeader.Kind.export.rawValue: self = .header(try AuditExportHeader(from: decoder))
        case AuditExportEnd.Kind.exportEnd.rawValue: self = .end(try AuditExportEnd(from: decoder))
        default: self = .record(try AuditTrailLine(from: decoder))
        }
    }
}

// The records an export keeps: a machine's by its identifiers and names, as the trail's index knows them, an agent
// client's by its name, and the results and job ends of the calls it kept.
public struct AuditExportFilter: Hashable, Sendable {
    public var machineIDs: Set<VirtualMachineID>
    public var machineNames: Set<String>
    public var client: String?
    private var taken: Set<UInt64> = []

    // `machine` is what the person named; `machines` the trail's names by identifier, which it adds.
    public init(machine: String?, client: String?, machines: [VirtualMachineID: [String]]) {
        var ids = Set<VirtualMachineID>()
        var names = Set<String>()
        if let machine {
            let id = VirtualMachineID(machine)
            let name = id == nil ? (AuditMachine(name: machine).name ?? machine) : nil
            ids.formUnion(id.map { [$0] } ?? [])
            names.formUnion(name.map { [$0] } ?? [])
            for (known, knownNames) in machines where known == id || name.map(knownNames.contains) == true {
                ids.insert(known)
                names.formUnion(knownNames)
            }
        }
        machineIDs = ids
        machineNames = names
        self.client = client
    }

    public var isEmpty: Bool {
        machineIDs.isEmpty && machineNames.isEmpty && client == nil
    }

    public mutating func takes(_ record: AuditRecord) -> Bool {
        guard !isEmpty else { return true }
        let follows = record.ref.map(taken.contains) ?? false
        if !machineIDs.isEmpty || !machineNames.isEmpty, !follows, !matchesMachine(record) {
            return false
        }
        if let client, !follows,
            record.by?.client.map({ $0.caseInsensitiveCompare(client) == .orderedSame }) != true
        {
            return false
        }
        taken.insert(record.seq)
        return true
    }

    private func matchesMachine(_ record: AuditRecord) -> Bool {
        if let id = record.machine?.id {
            return machineIDs.contains(id)
        }
        return record.machine?.name.map(machineNames.contains) ?? false
    }
}
