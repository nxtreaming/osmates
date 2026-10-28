import Foundation
import OSMatesDomain

// Serves the trail's reading requests beside its writer: it takes the current file's length and the head in one call
// and reads the rest by itself, so reading or verifying never holds a request (ADR-0098 point 6).
public struct AuditReader: AuditService, Sendable {
    private let store: any AuditStore
    private let heads: any AuditHeads
    private let snapshot: @Sendable () async -> AuditSnapshot
    private let now: @Sendable () -> Date

    public init(
        store: any AuditStore, heads: any AuditHeads, snapshot: @escaping @Sendable () async -> AuditSnapshot,
        now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.store = store
        self.heads = heads
        self.snapshot = snapshot
        self.now = now
    }

    // The files in seq order up to the one being written, which is read up to the snapshot's length.
    private func files(upTo snapshot: AuditSnapshot) throws -> [String] {
        let names = AuditFile.ordered(try store.list().map(\.name))
        guard let current = snapshot.file, let index = names.firstIndex(of: current) else { return names }
        return Array(names[...index])
    }

    private func read(_ name: String, _ snapshot: AuditSnapshot) throws -> Data {
        try store.read(name, upTo: name == snapshot.file ? snapshot.length : nil)
    }

    public func auditRecords(_ query: AuditQuery) async throws -> AuditPage {
        guard (1...AuditQuery.maximumLimit).contains(query.limit) else {
            throw ServiceError.invalidInput("A page holds 1 to \(AuditQuery.maximumLimit) records.")
        }
        let snapshot = await snapshot()
        let names = try files(upTo: snapshot)
        let machine = try query.machine.map { try machineFilter($0, in: names, snapshot) }
        let session = query.session.map { Data(Self.json($0).utf8) }
        let filtered = machine != nil || session != nil
        // A result or a job's end names its call by `ref`, which the filter took.
        var taken = Set<UInt64>()
        var entries: [AuditEntry] = []
        var bytes = 0
        var past = query.after == nil
        for name in names {
            if let seqs = query.seqs, let first = AuditFile.firstSeq(of: name), first > seqs.upperBound {
                break
            }
            if !filtered, !past, let cursor = query.after, cursor.file != name {
                continue
            }
            for (index, line) in AuditLine.lines(of: try read(name, snapshot)).lines.enumerated() {
                let number = index + 1
                let wasPast = past
                if let cursor = query.after, cursor.file == name, cursor.line == number {
                    past = true
                }
                guard wasPast || filtered else { continue }
                let refers = line.range(of: Self.refMember) != nil
                if let machine, !refers, !machine.needles.contains(where: { line.range(of: $0) != nil }) {
                    continue
                }
                if let session, !refers, line.range(of: session) == nil {
                    continue
                }
                guard case .success(let parsed) = AuditLine.parse(line) else {
                    if wasPast, !filtered, query.since == nil, query.seqs == nil {
                        entries.append(
                            AuditEntry(file: name, line: number, text: String(decoding: line, as: UTF8.self)))
                    }
                    continue
                }
                let record = parsed.record
                let follows = record.ref.map(taken.contains) ?? false
                if let machine, !machine.matches(record), !follows {
                    continue
                }
                if let wanted = query.session, record.by?.session != wanted, !follows {
                    continue
                }
                if filtered {
                    taken.insert(record.seq)
                }
                guard wasPast else { continue }
                if let since = query.since, let date = record.date, date < since {
                    continue
                }
                if let seqs = query.seqs, !seqs.contains(record.seq) {
                    continue
                }
                if !entries.isEmpty, entries.count >= query.limit || bytes + line.count > AuditQuery.maximumBytes {
                    let last = entries[entries.count - 1]
                    return AuditPage(entries: entries, next: AuditCursor(file: last.file, line: last.line))
                }
                entries.append(AuditEntry(file: name, line: number, text: String(decoding: line, as: UTF8.self)))
                bytes += line.count
            }
        }
        return AuditPage(entries: entries, next: nil)
    }

    private static let refMember = Data(#""ref":"#.utf8)

    private struct MachineFilter {
        var names: Set<String>
        var ids: Set<VirtualMachineID>
        var needles: [Data]

        // A record that names only a machine's name is taken by that name.
        func matches(_ record: AuditRecord) -> Bool {
            if let id = record.machine?.id { return ids.contains(id) }
            return record.machine?.name.map(names.contains) ?? false
        }
    }

    // A machine by its name or identifier, with every identifier a record gave that name and every name a record gave
    // that identifier.
    private func machineFilter(_ machine: String, in files: [String], _ snapshot: AuditSnapshot) throws
        -> MachineFilter
    {
        let id = VirtualMachineID(machine)
        let name = id == nil ? AuditMachine(name: machine).name ?? machine : nil
        let needle = Data(((id?.description).map { "\"\($0)\"" } ?? ("\"name\":" + Self.json(name ?? machine))).utf8)
        var ids = Set(id.map { [$0] } ?? [])
        var names = Set(name.map { [$0] } ?? [])
        for file in files {
            for line in AuditLine.lines(of: try read(file, snapshot)).lines where line.range(of: needle) != nil {
                guard case .success(let parsed) = AuditLine.parse(line), let found = parsed.record.machine else {
                    continue
                }
                if let id, found.id == id, let other = found.name {
                    names.insert(other)
                } else if let name, found.name == name, let other = found.id {
                    ids.insert(other)
                }
            }
        }
        let needles =
            names.map { Data(("\"name\":" + Self.json($0)).utf8) } + ids.map { Data("\"\($0.description)\"".utf8) }
        return MachineFilter(names: names, ids: ids, needles: needles)
    }

    // A string as the trail's JSONEncoder writes it.
    private static func json(_ text: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return (try? encoder.encode(text)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\(text)\""
    }

    public func auditMachines() async throws -> [AuditedMachine] {
        let snapshot = await snapshot()
        var machines: [VirtualMachineID: AuditedMachine] = [:]
        var ids: [String: VirtualMachineID] = [:]
        for name in try files(upTo: snapshot) {
            for line in AuditLine.lines(of: try read(name, snapshot)).lines {
                guard case .success(let parsed) = AuditLine.parse(line) else { continue }
                let record = parsed.record
                let id = record.machine?.id ?? record.machine?.name.flatMap { ids[$0] }
                guard let id else { continue }
                var machine = machines[id] ?? AuditedMachine(id: id)
                machine.records += 1
                if let name = record.machine?.name {
                    ids[name] = id
                    if !machine.names.contains(name) {
                        machine.names.append(name)
                    }
                }
                if record.type == .event, record.op == "created" {
                    machine.created = record.time
                    machine.origin = record.detail["origin"]?.string
                    machine.isEphemeral = record.detail["ephemeral"]?.bool ?? false
                    machine.creator = record.detail["creator"]?.string
                    machine.deleted = nil
                } else if record.type == .event, record.op == "deleted" {
                    machine.deleted = record.time
                }
                machines[id] = machine
            }
        }
        return machines.values.sorted { ($0.created ?? "", $0.id.description) < ($1.created ?? "", $1.id.description) }
    }

    // Off the request's task at utility priority: a long trail decodes millions of lines. The heads are those logged
    // up to the snapshot, whose records were read.
    public func verifyAudit() async throws -> AuditVerification {
        let (heads, now) = (heads, now)
        return try await Task.detached(priority: .utility) {
            let (snapshot, files) = try await readAll()
            var notes: [String] = []
            var logged: [AuditHead] = []
            let start = files.first.flatMap(Self.firstTime) ?? snapshot.time
            do {
                logged = try await heads.published(from: start, to: snapshot.time).filter { head in
                    guard case .systemLog(let date, _) = head.source else { return true }
                    return date <= snapshot.time
                }
            } catch {
                notes.append("The heads in the system log could not be read: \(error)")
            }
            var verification = AuditChain.verify(
                files, heads: (snapshot.head.map { [$0] } ?? []) + logged, now: now())
            verification.notes += notes
            return verification
        }.value
    }

    // Every file up to a snapshot, read again from a new one when retention removed a file meanwhile.
    private func readAll() async throws -> (AuditSnapshot, [AuditFile]) {
        var attempt = 0
        while true {
            attempt += 1
            let snapshot = await snapshot()
            let files = Result {
                try files(upTo: snapshot).map { AuditFile(name: $0, data: try read($0, snapshot)) }
            }
            if attempt < 3, await self.snapshot().removals != snapshot.removals {
                continue
            }
            return (snapshot, try files.get())
        }
    }

    private static func firstTime(_ file: AuditFile) -> Date? {
        guard let first = AuditLine.lines(of: file.data).lines.first, case .success(let parsed) = AuditLine.parse(first)
        else { return nil }
        return parsed.record.date
    }
}
