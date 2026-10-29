import Foundation
import OSMatesDomain

// Serves the trail's reading requests beside its writer: it takes the current file's length and the head in one call
// and reads the rest by itself, so reading or verifying never holds a request (ADR-0098 point 6).
public struct AuditReader: AuditService, Sendable {
    // What a page newest first reads at a time before where it is (ADR-0107 point 8).
    static let chunk: UInt64 = 1 << 20
    private static let lineFeed: UInt8 = 0x0A

    private let store: any AuditStore
    private let heads: any AuditHeads
    private let snapshot: @Sendable () async -> AuditSnapshot
    private let now: @Sendable () -> Date
    private let poll: Duration

    public init(
        store: any AuditStore, heads: any AuditHeads, snapshot: @escaping @Sendable () async -> AuditSnapshot,
        now: @escaping @Sendable () -> Date = { .now }, poll: Duration = .milliseconds(250)
    ) {
        self.store = store
        self.heads = heads
        self.snapshot = snapshot
        self.now = now
        self.poll = poll
    }

    // The files in seq order up to the one being written, which is read up to the snapshot's length.
    private func files(upTo snapshot: AuditSnapshot) throws -> [String] {
        let names = AuditFile.ordered(try store.fileNames())
        guard let current = snapshot.file, let index = names.firstIndex(of: current) else { return names }
        return Array(names[...index])
    }

    private func end(of name: String, _ snapshot: AuditSnapshot) -> UInt64? {
        name == snapshot.file ? snapshot.length : nil
    }

    private func read(_ name: String, _ snapshot: AuditSnapshot) throws -> Data {
        try store.read(name, from: 0, upTo: end(of: name, snapshot))
    }

    public func auditRecords(_ query: AuditQuery) async throws -> AuditPage {
        try Self.validate(query)
        var snapshot = await snapshot()
        if let after = query.after, query.wait > .zero {
            guard let grown = try await wait(past: after, for: query.wait, from: snapshot) else {
                return AuditPage(entries: [], next: nil, end: after)
            }
            snapshot = grown
        }
        if query.newestFirst {
            return try newestFirst(query, snapshot)
        }
        if query.machine != nil || query.session != nil {
            return try filtered(query, snapshot)
        }
        return try forward(query, snapshot)
    }

    private static func validate(_ query: AuditQuery) throws {
        guard (1...AuditQuery.maximumLimit).contains(query.limit) else {
            throw ServiceError.invalidInput("A page holds 1 to \(AuditQuery.maximumLimit) records.")
        }
        if query.newestFirst {
            guard query.machine == nil, query.session == nil else {
                throw ServiceError.invalidInput("A page of the newest records first takes no machine or session.")
            }
            guard query.after == nil, query.wait == .zero, query.until == nil else {
                throw ServiceError.invalidInput(
                    "A page of the newest records first goes on before a line and waits for nothing.")
            }
        } else if query.before != nil {
            throw ServiceError.invalidInput("Only a page of the newest records first goes on before a line.")
        }
        guard query.wait >= .zero, query.wait <= AuditQuery.maximumWait else {
            throw ServiceError.invalidInput("A page waits at most 30 seconds for a record.")
        }
        if query.wait > .zero {
            guard query.after != nil, query.machine == nil, query.session == nil else {
                throw ServiceError.invalidInput("A page waits for a record only after a line, for every machine.")
            }
        }
    }

    // A cursor's byte starts a line: the first of its file, or one after a line feed.
    private func checkLineStart(_ cursor: AuditCursor, in names: [String]) throws {
        guard cursor.offset > 0, names.contains(cursor.file) else { return }
        let byte = try store.read(cursor.file, from: cursor.offset - 1, upTo: cursor.offset)
        guard byte.first == Self.lineFeed else {
            throw ServiceError.invalidInput("The page's cursor is not at the start of a line of the trail.")
        }
    }

    // A cursor at the snapshot's end costs one snapshot a poll and no read; nil once the wait ended with nothing.
    private func wait(past cursor: AuditCursor, for wait: Duration, from snapshot: AuditSnapshot) async throws
        -> AuditSnapshot?
    {
        var snapshot = snapshot
        let deadline = ContinuousClock.now + wait
        while cursor.file == snapshot.file, cursor.offset >= snapshot.length {
            let left = deadline - ContinuousClock.now
            guard left > .zero else { return nil }
            try await Task.sleep(for: min(poll, left))
            snapshot = await self.snapshot()
        }
        return snapshot
    }

    // Every record from the cursor on, seeking past it; files wholly below `seqs` are skipped by their names.
    private func forward(_ query: AuditQuery, _ snapshot: AuditSnapshot) throws -> AuditPage {
        let names = try files(upTo: snapshot)
        if let after = query.after {
            try checkLineStart(after, in: names)
        }
        var entries: [AuditEntry] = []
        var bytes = 0
        var last: AuditCursor?
        var position: AuditCursor?
        for (index, name) in names.enumerated() {
            var offset: UInt64 = 0
            var number = 0
            if let after = query.after {
                if name == after.file {
                    offset = after.offset
                    number = after.line
                } else if AuditFile.ordered([name, after.file]).first == name {
                    continue
                }
            }
            // A file that began past `until` holds nothing before it.
            if let until = query.until, let start = AuditFile.start(of: name), start > until {
                return AuditPage(entries: entries, next: nil)
            }
            if let seqs = query.seqs {
                if let first = AuditFile.firstSeq(of: name), first > seqs.upperBound {
                    return AuditPage(entries: entries, next: nil)
                }
                if index + 1 < names.count, let next = AuditFile.firstSeq(of: names[index + 1]),
                    next <= seqs.lowerBound
                {
                    continue
                }
            }
            position = AuditCursor(file: name, line: number, offset: offset)
            let data = try store.read(name, from: offset, upTo: end(of: name, snapshot))
            var start = data.startIndex
            while let feed = data[start...].firstIndex(of: Self.lineFeed) {
                let line = data[start..<feed]
                number += 1
                start = data.index(after: feed)
                let cursor = AuditCursor(
                    file: name, line: number, offset: offset + UInt64(data.distance(from: data.startIndex, to: start)))
                position = cursor
                switch AuditLine.parse(line) {
                case .failure:
                    guard query.since == nil, query.seqs == nil else { continue }
                case .success(let parsed):
                    let record = parsed.record
                    if let until = query.until, let date = record.date, date > until {
                        return AuditPage(entries: entries, next: nil)
                    }
                    if let seqs = query.seqs, record.seq > seqs.upperBound {
                        return AuditPage(entries: entries, next: nil)
                    }
                    if let since = query.since, let date = record.date, date < since {
                        continue
                    }
                    if let seqs = query.seqs, !seqs.contains(record.seq) {
                        continue
                    }
                }
                if !entries.isEmpty, entries.count >= query.limit || bytes + line.count > AuditQuery.maximumBytes {
                    return AuditPage(entries: entries, next: last)
                }
                entries.append(AuditEntry(file: name, line: number, text: String(decoding: line, as: UTF8.self)))
                bytes += line.count
                last = cursor
            }
        }
        return AuditPage(entries: entries, next: nil, end: position)
    }

    // From the snapshot's end, or before the cursor, back to the first record older than `since` or below `seqs`. A file
    // entered from its end is read once to number its lines; then it is read backward a chunk at a time.
    private func newestFirst(_ query: AuditQuery, _ snapshot: AuditSnapshot) throws -> AuditPage {
        let names = try files(upTo: snapshot)
        var first = names.count - 1
        if let before = query.before {
            guard let index = names.firstIndex(of: before.file) else { return AuditPage(entries: [], next: nil) }
            try checkLineStart(before, in: names)
            first = index
        }
        var entries: [AuditEntry] = []
        var bytes = 0
        var last: AuditCursor?
        var end: AuditCursor?
        for index in stride(from: first, through: 0, by: -1) {
            let name = names[index]
            if let seqs = query.seqs, let firstSeq = AuditFile.firstSeq(of: name), firstSeq > seqs.upperBound {
                continue
            }
            // The file before one that began at `since` or earlier ends before it. A name gives its start in whole
            // seconds, up to a second early.
            if let since = query.since, index < first, index + 1 < names.count,
                let next = AuditFile.start(of: names[index + 1]), next.addingTimeInterval(1) <= since
            {
                return AuditPage(entries: entries, next: nil, end: end)
            }
            // `position` is where the line read next ends, and `number` the number of the line that starts there.
            var position: UInt64
            var number: Int
            if let before = query.before, index == first {
                position = before.offset
                number = before.line
            } else {
                let counted = try lines(of: name, snapshot)
                position = counted.end
                number = counted.count + 1
                if query.before == nil, index == names.count - 1 {
                    end = AuditCursor(file: name, line: counted.count, offset: counted.end)
                }
            }
            // The bytes from `bufferStart` up to `position`; each line ends with the feed at `position - 1`.
            var buffer = Data()
            var bufferStart = position
            while position > 0 {
                var lineStart: UInt64
                while true {
                    let feed = Int(position - bufferStart) - 1
                    if feed > 0, let found = buffer.prefix(feed).lastIndex(of: Self.lineFeed) {
                        lineStart = bufferStart + UInt64(buffer.distance(from: buffer.startIndex, to: found)) + 1
                        break
                    }
                    if bufferStart == 0 {
                        lineStart = 0
                        break
                    }
                    let start = bufferStart > Self.chunk ? bufferStart - Self.chunk : 0
                    buffer = try store.read(name, from: start, upTo: bufferStart) + buffer.prefix(feed + 1)
                    bufferStart = start
                }
                let from = buffer.index(buffer.startIndex, offsetBy: Int(lineStart - bufferStart))
                let to = buffer.index(buffer.startIndex, offsetBy: Int(position - bufferStart) - 1)
                let line = buffer[from..<to]
                number -= 1
                position = lineStart
                if case .success(let parsed) = AuditLine.parse(Data(line)) {
                    let record = parsed.record
                    if let since = query.since, let date = record.date, date < since {
                        return AuditPage(entries: entries, next: nil, end: end)
                    }
                    if let seqs = query.seqs {
                        if record.seq < seqs.lowerBound {
                            return AuditPage(entries: entries, next: nil, end: end)
                        }
                        if record.seq > seqs.upperBound {
                            continue
                        }
                    }
                }
                if !entries.isEmpty, entries.count >= query.limit || bytes + line.count > AuditQuery.maximumBytes {
                    return AuditPage(entries: entries, next: last, end: end)
                }
                entries.append(AuditEntry(file: name, line: number, text: String(decoding: line, as: UTF8.self)))
                bytes += line.count
                last = AuditCursor(file: name, line: number, offset: lineStart)
            }
        }
        return AuditPage(entries: entries, next: nil, end: end)
    }

    // How many lines a file holds up to the snapshot, and the byte after its last line feed.
    private func lines(of name: String, _ snapshot: AuditSnapshot) throws -> (count: Int, end: UInt64) {
        let stop = end(of: name, snapshot)
        var offset: UInt64 = 0
        var count = 0
        var end: UInt64 = 0
        while stop.map({ offset < $0 }) ?? true {
            let data = try store.read(name, from: offset, upTo: min(stop ?? .max, offset + Self.chunk))
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var next = base
                let limit = base + raw.count
                while next < limit, let found = memchr(next, Int32(Self.lineFeed), limit - next) {
                    count += 1
                    end = offset + UInt64(UnsafeRawPointer(found) - base) + 1
                    next = UnsafeRawPointer(found) + 1
                }
            }
            offset += UInt64(data.count)
            guard UInt64(data.count) == Self.chunk else { break }
        }
        return (count, end)
    }

    // Every file from the first, as a result follows its call by `ref`, which the filter took.
    private func filtered(_ query: AuditQuery, _ snapshot: AuditSnapshot) throws -> AuditPage {
        let names = try files(upTo: snapshot)
        let machine = try query.machine.map { try machineFilter($0, in: names, snapshot) }
        let session = query.session.map { Data(Self.json($0).utf8) }
        var taken = Set<UInt64>()
        var entries: [AuditEntry] = []
        var bytes = 0
        var past = query.after == nil
        var last: AuditCursor?
        var position: AuditCursor?
        for name in names {
            if let seqs = query.seqs, let first = AuditFile.firstSeq(of: name), first > seqs.upperBound {
                return AuditPage(entries: entries, next: nil)
            }
            let data = try read(name, snapshot)
            for (index, line) in AuditLine.lines(of: data).lines.enumerated() {
                let number = index + 1
                let cursor = AuditCursor(
                    file: name, line: number,
                    offset: UInt64(data.distance(from: data.startIndex, to: line.endIndex)) + 1)
                position = cursor
                let wasPast = past
                if let after = query.after, after.file == name, after.line == number {
                    past = true
                }
                let refers = line.range(of: Self.refMember) != nil
                if let machine, !refers, !machine.needles.contains(where: { line.range(of: $0) != nil }) {
                    continue
                }
                if let session, !refers, line.range(of: session) == nil {
                    continue
                }
                guard case .success(let parsed) = AuditLine.parse(line) else { continue }
                let record = parsed.record
                let follows = record.ref.map(taken.contains) ?? false
                if let machine, !machine.matches(record), !follows {
                    continue
                }
                if let wanted = query.session, record.by?.session != wanted, !follows {
                    continue
                }
                taken.insert(record.seq)
                guard wasPast else { continue }
                if let until = query.until, let date = record.date, date > until {
                    return AuditPage(entries: entries, next: nil)
                }
                if let since = query.since, let date = record.date, date < since {
                    continue
                }
                if let seqs = query.seqs, !seqs.contains(record.seq) {
                    continue
                }
                if !entries.isEmpty, entries.count >= query.limit || bytes + line.count > AuditQuery.maximumBytes {
                    return AuditPage(entries: entries, next: last)
                }
                entries.append(AuditEntry(file: name, line: number, text: String(decoding: line, as: UTF8.self)))
                bytes += line.count
                last = cursor
            }
        }
        return AuditPage(entries: entries, next: nil, end: position)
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
