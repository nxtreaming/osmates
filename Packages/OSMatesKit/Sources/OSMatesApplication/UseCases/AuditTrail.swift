import Foundation
import OSMatesDomain

// The one writer of the audit trail in osmatesd: numbers, chains and writes records through its store, begins files
// and removes old ones, and publishes its heads (ADR-0098). Nothing reads here but its own snapshot and the index of
// its machines, which each record written adds to.
public actor AuditTrail: AuditRecorder {
    public struct Identity: Sendable {
        public var build: String
        public var version: String
        public var processIdentifier: Int32
        public var account: String

        public init(build: String, version: String, processIdentifier: Int32, account: String) {
            self.build = build
            self.version = version
            self.processIdentifier = processIdentifier
            self.account = account
        }
    }

    public struct Timing: Sendable {
        // How often a new osmatesd asks for the lock the one going away still holds.
        public var lockRetry: Duration
        // How long an agent's call waits for the trail to open.
        public var agentWait: Duration
        // How long after a failed open a record tries again.
        public var reopen: Duration
        // The clock an agent's call waits for the trail on, which tests replace.
        var agentWaitClock: any Clock<Duration> = ContinuousClock()

        public init(
            lockRetry: Duration = .milliseconds(500), agentWait: Duration = .seconds(5), reopen: Duration = .seconds(5)
        ) {
            self.lockRetry = lockRetry
            self.agentWait = agentWait
            self.reopen = reopen
        }
    }

    // At most this many records wait in memory while the trail opens.
    public static let maximumWaiting = 1000

    private enum Phase: Equatable {
        case closed
        case opening
        case open
        case failed(String)
        case shut
    }

    private struct Pending {
        var record: AuditRecord
        // The call this record is, and the call it refers to.
        var ticket: AuditTicket?
        var refers: AuditTicket?
    }

    private struct TicketState {
        var seq: UInt64?
        var startsJob: Bool
        var callFailed = false
        var resultDone = false
        var jobDone = false
    }

    private struct Gap {
        var count: Int64
        var from: String
        var to: String
        var reason: String
    }

    private let store: any AuditStore
    private let heads: any AuditHeads
    // What `auditMachines` answers from, which each record written adds to.
    public nonisolated let machines: AuditMachineIndex
    private let retention: AuditRetention
    private let identity: Identity
    private let timing: Timing
    private let now: @Sendable () -> Date
    private let notes: AsyncStream<AuditNote>
    private let noteInput: AsyncStream<AuditNote>.Continuation

    private var phase = Phase.closed
    private var lastFailedOpen: ContinuousClock.Instant?
    private var seq: UInt64 = 0
    private var lastHash = AuditLine.genesis
    private var current: (name: String, started: Date, size: UInt64)?
    private var waiting: [Pending] = []
    private var gap: Gap?
    private var nextTicket: UInt64 = 0
    // By a ticket's number, which a ticket with its seq still names.
    private var tickets: [UInt64: TicketState] = [:]
    private var sinceHead = 0
    private var lastHead: Date
    private var readingNotes = false
    // Files retention removed, which a reader's second snapshot compares, and those it could not remove, which it
    // does not try again while this osmatesd runs.
    private var removals = 0
    private var unremovable: Set<String> = []

    // `saved` keeps the machines of each closed file, so a start reads only the files without them.
    public init(
        store: any AuditStore, heads: any AuditHeads, identity: Identity, retention: AuditRetention = AuditRetention(),
        timing: Timing = Timing(), saved: (any AuditIndexStore)? = nil, now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.store = store
        self.heads = heads
        machines = AuditMachineIndex(store: store, saved: saved)
        self.identity = identity
        self.retention = retention
        self.timing = timing
        self.now = now
        lastHead = now()
        (notes, noteInput) = AsyncStream.makeStream(of: AuditNote.self)
    }

    // MARK: - Opening and closing

    // Waits for another osmatesd's lock, ends what it left, begins a file and writes what waited.
    public func open() async {
        guard phase == .closed || isRetryable else { return }
        phase = .opening
        await opening()
    }

    private func opening() async {
        startReadingNotes()
        do {
            while try !store.lock() {
                try await Task.sleep(for: timing.lockRetry)
            }
            guard phase == .opening else { return }
            let files = try store.list()
            let (found, previous) = try lastRecord(of: files)
            // A file left with UF_APPEND, as after a crash, is never appended to again.
            for file in files {
                try? store.seal(file.name)
            }
            try begin(after: previous, found: found)
            expire(files)
            machines.prepare()
            phase = .open
            lastFailedOpen = nil
            let waited = waiting
            waiting = []
            for pending in waited {
                submit(pending)
            }
        } catch {
            fail(String(describing: error))
        }
    }

    private var isRetryable: Bool {
        guard case .failed = phase else { return false }
        guard let lastFailedOpen else { return true }
        return ContinuousClock.now - lastFailedOpen >= timing.reopen
    }

    private func fail(_ reason: String) {
        phase = .failed(reason)
        lastFailedOpen = .now
        for pending in waiting {
            count(pending, reason: reason)
            settle(pending)
        }
        waiting = []
    }

    // The newest record that parses, what was found after it, and the file it is in. A seq of `AuditRecord.maximumSeq`
    // or more was never osmatesd's: it is passed over and named, never added to.
    private func lastRecord(of files: [AuditFileSummary]) throws -> (
        found: String, previous: (file: String, seq: UInt64, hash: String)?
    ) {
        var passed: String?
        for name in AuditFile.ordered(files.map(\.name)).reversed() {
            let (lines, rest) = AuditLine.lines(of: try store.read(name, from: 0, upTo: nil))
            var found = passed ?? (rest == nil ? "complete" : "incomplete")
            for (index, line) in lines.enumerated().reversed() {
                guard case .success(let parsed) = AuditLine.parse(line) else {
                    found = "line \(index + 1) is not a record"
                    continue
                }
                guard parsed.record.seq < AuditRecord.maximumSeq else {
                    let named =
                        "\(name) line \(index + 1) holds record \(parsed.record.seq), which no record can follow"
                    passed = named
                    found = named
                    continue
                }
                if !parsed.intact {
                    found = "line \(index + 1) does not hash to its hash"
                }
                return (found, (name, parsed.record.seq, parsed.hash))
            }
        }
        return (passed ?? "nothing", nil)
    }

    private func begin(after previous: (file: String, seq: UInt64, hash: String)?, found: String) throws {
        if let previous {
            seq = previous.seq
            lastHash = previous.hash
        }
        let started = now()
        let name = AuditFile.name(first: seq + 1, at: started)
        var detail: [String: AuditValue] = [
            "found": AuditValue(found), "build": AuditValue(identity.build), "version": AuditValue(identity.version),
            "pid": AuditValue(identity.processIdentifier), "account": AuditValue(identity.account),
        ]
        if let previous {
            detail["previous"] = AuditValue(previous.file)
            detail["previousSeq"] = AuditValue(previous.seq)
            detail["previousHash"] = AuditValue(previous.hash)
        }
        let record = AuditRecord(
            seq: seq + 1, time: AuditRecord.time(started), type: .file, by: .osmatesd, detail: detail, prev: lastHash)
        let (line, hash) = try AuditLine.encode(record)
        // Live in the index before it exists, so no reader takes it for a closed file.
        machines.begin(name)
        do {
            try store.begin(name, first: line)
        } catch {
            machines.discard(name)
            throw error
        }
        seq += 1
        lastHash = hash
        current = (name, started, UInt64(line.count))
        publishHead()
    }

    // A file that is no longer the one written ends; the next file's record says what was found. Without a next
    // file the trail fails, and the next record opens it again.
    private func rotate(found: String) throws {
        guard let current else { return }
        try? store.close()
        try? store.seal(current.name)
        if found == "complete" {
            machines.close(current.name, size: current.size, lastHash: lastHash)
        } else {
            machines.discard(current.name)
        }
        do {
            let files = try store.list()
            try begin(after: (current.name, seq, lastHash), found: found)
            expire(files)
        } catch {
            self.current = nil
            fail(String(describing: error))
            throw error
        }
    }

    // Housekeeping that never stops the trail: a file it cannot remove stays, and a record says why once.
    private func expire(_ files: [AuditFileSummary]) {
        guard let current else { return }
        let total = files.reduce(UInt64(0)) { $0 + $1.size }
        for (name, reason) in retention.expired(files, current: current.name, now: now())
        where !unremovable.contains(name) {
            guard let file = files.first(where: { $0.name == name }) else { continue }
            var detail: [String: AuditValue] = [
                "file": AuditValue(name), "size": AuditValue(total), "reason": AuditValue(reason),
            ]
            if let first = file.first, let last = file.last {
                detail["first"] = AuditValue(first)
                detail["last"] = AuditValue(last)
            }
            if let hash = file.lastHash {
                detail["lastHash"] = AuditValue(hash)
            }
            do {
                try write(record(.prune, by: .osmatesd, op: "prune", detail: detail))
            } catch {
                return
            }
            do {
                try store.remove(name)
                machines.remove(name)
                removals += 1
            } catch {
                unremovable.insert(name)
                var failed = record(.prune, by: .osmatesd, op: "prune", detail: ["file": AuditValue(name)])
                failed.outcome = AuditOutcome(.failed, error: "remove", text: String(describing: error))
                try? write(failed)
            }
        }
    }

    public func close() async {
        guard phase == .open else {
            phase = .shut
            return
        }
        publishHead()
        try? store.close()
        if let current {
            machines.close(current.name, size: current.size, lastHash: lastHash)
        }
        store.unlock()
        phase = .shut
    }

    // The file being written, its length so far and the newest record, which a reader takes in one call, with the
    // time and how many files retention removed so far.
    public func snapshot() -> AuditSnapshot {
        AuditSnapshot(
            file: current?.name, length: current?.size ?? 0,
            head: current.map { AuditHead(seq: seq, hash: lastHash, file: $0.name) }, time: now(),
            removals: removals)
    }

    // MARK: - Recording

    public func begin(_ call: AuditCall, by actor: AuditActor, tool: AuditToolCall?) async throws -> AuditTicket? {
        nextTicket += 1
        let ticket = AuditTicket(nextTicket)
        tickets[ticket.rawValue] = TicketState(startsJob: call.startsJob)
        let pending = Pending(
            record: record(
                .call, by: actor, machine: call.machine, tool: tool, op: call.op, detail: call.detail),
            ticket: ticket)
        // A program in a guest is refused as an agent is when its call cannot be written (ADR-0131).
        guard actor.kind == .agent || actor.kind == .guest else {
            submit(pending)
            return AuditTicket(ticket.rawValue, seq: tickets[ticket.rawValue]?.seq)
        }
        do {
            try await waitUntilOpen(on: timing.agentWaitClock)
            try write(pending)
        } catch {
            tickets[ticket.rawValue] = nil
            if case .failed(let reason) = phase {
                throw ServiceError.auditUnavailable(reason)
            }
            throw ServiceError.auditUnavailable(String(describing: error))
        }
        return AuditTicket(ticket.rawValue, seq: tickets[ticket.rawValue]?.seq)
    }

    private func waitUntilOpen(on clock: some Clock<Duration>) async throws {
        ensureOpening()
        let deadline = clock.now.advanced(by: timing.agentWait)
        while phase != .open {
            if case .failed(let reason) = phase {
                throw ServiceError.auditUnavailable(reason)
            }
            guard phase != .shut else { throw ServiceError.auditUnavailable("osmatesd is exiting") }
            guard clock.now < deadline else {
                throw ServiceError.auditUnavailable("the trail did not open within \(timing.agentWait)")
            }
            try await clock.sleep(for: .milliseconds(20))
        }
    }

    public func end(_ ticket: AuditTicket?, _ outcome: AuditOutcome, detail: [String: AuditValue]) async {
        var pending = Pending(record: record(.result, detail: detail), refers: ticket)
        pending.record.outcome = outcome
        if let ticket, outcome.result != .ok {
            tickets[ticket.rawValue]?.callFailed = true
        }
        submit(pending)
    }

    public func session(_ actor: AuditActor, opened: Bool, detail: [String: AuditValue]) async {
        submit(Pending(record: record(.session, by: actor, op: opened ? "open" : "end", detail: detail)))
        if !opened, actor.kind == .agent, phase == .open {
            publishHead()
        }
    }

    public func jobEnded(_ status: JobStatus, ticket: AuditTicket?) async {
        var pending = Pending(
            record: record(
                .job, machine: status.machine.isEmpty ? nil : AuditMachine(name: status.machine),
                op: status.kind.rawValue,
                detail: AuditDetail.jobEnd(status)))
        pending.record.job = status.id
        pending.record.outcome = AuditOutcome(
            status.state == .succeeded ? .ok : status.state == .cancelled ? .cancelled : .failed)
        pending.refers = ticket
        submit(pending)
    }

    public func recording(_ note: RecordingNote) async {
        submit(
            Pending(
                record: record(
                    .event, by: .osmatesd, machine: note.machine, op: note.op, detail: AuditDetail.recording(note))))
    }

    public nonisolated func note(_ note: AuditNote) {
        noteInput.yield(note)
    }

    private func startReadingNotes() {
        guard !readingNotes else { return }
        readingNotes = true
        let notes = notes
        Task { [weak self] in
            for await note in notes {
                await self?.record(note)
            }
        }
    }

    private func record(_ note: AuditNote) {
        switch note {
        case .event(let event, let configuration):
            for (op, audited) in event.kind.auditLines {
                var detail = audited
                if let configuration {
                    if let origin = configuration.origin {
                        detail["origin"] = AuditValue(origin.name + (origin.snapshot.map { "@\($0)" } ?? ""))
                        detail["originID"] = AuditValue(origin.machine.description)
                    }
                    detail["ephemeral"] = AuditValue(configuration.isEphemeral)
                    if let creator = configuration.creator {
                        detail["creator"] = AuditValue(creator)
                    }
                }
                var pending = Pending(
                    record: record(
                        .event, machine: AuditMachine(id: event.machine, name: event.name), op: op, detail: detail))
                pending.record.time = AuditRecord.time(event.date)
                submit(pending)
            }
        case .snapshot(let machine, let snapshot):
            submit(
                Pending(
                    record: record(
                        .event, by: .osmatesd, machine: machine, op: "snapshot",
                        detail: [
                            "snapshot": AuditValue(snapshot.id.uuidString), "name": AuditValue(snapshot.name),
                            "origin": AuditValue(snapshot.origin.kind.rawValue),
                            "memory": AuditValue(snapshot.includesMemory),
                        ])))
        case .snapshotsPruned(let machine, let snapshots):
            submit(
                Pending(
                    record: record(
                        .event, by: .osmatesd, machine: machine, op: "snapshotsPruned",
                        detail: ["snapshots": .texts(snapshots.map(\.id.uuidString))])))
        case .auditExport(let run):
            var pending = Pending(
                record: record(.event, by: .osmatesd, op: "auditExported", detail: AuditDetail.export(run)))
            pending.record.outcome =
                switch run.outcome {
                case .exported: .ok
                case .refused: AuditOutcome(.refused, error: "editionRequired", reason: run.reason)
                case .failed: AuditOutcome(.failed, text: run.reason)
                }
            submit(pending)
        }
    }

    private func record(
        _ type: AuditRecordType, by actor: AuditActor? = nil, machine: AuditMachine? = nil,
        tool: AuditToolCall? = nil, op: String? = nil, detail: [String: AuditValue] = [:]
    ) -> AuditRecord {
        AuditRecord(
            seq: 0, time: AuditRecord.time(now()), type: type, by: actor, machine: machine, tool: tool, op: op,
            detail: detail, prev: "")
    }

    // Written now when the trail is open; kept while it opens; counted into the next gap when it cannot be written.
    private func submit(_ pending: Pending) {
        switch phase {
        case .open:
            do {
                try write(pending)
            } catch {
                count(pending, reason: String(describing: error))
            }
            settle(pending)
        case .closed, .opening:
            ensureOpening()
            guard waiting.count < Self.maximumWaiting else {
                count(pending, reason: "more than \(Self.maximumWaiting) records waited for the trail to open")
                settle(pending)
                return
            }
            waiting.append(pending)
        case .failed(let reason):
            count(pending, reason: reason)
            settle(pending)
            ensureOpening()
        case .shut:
            break
        }
    }

    // The phase says opening at once, so an agent's call waits for this attempt.
    private func ensureOpening() {
        guard phase == .closed || isRetryable else { return }
        phase = .opening
        Task { await self.opening() }
    }

    // A ticket goes once its call's result, and its job's end when the call started one, are written or counted.
    private func settle(_ pending: Pending) {
        guard let ticket = pending.refers?.rawValue, var state = tickets[ticket] else { return }
        switch pending.record.type {
        case .result: state.resultDone = true
        case .job: state.jobDone = true
        default: break
        }
        tickets[ticket] = state.resultDone && (!state.startsJob || state.callFailed || state.jobDone) ? nil : state
    }

    private func count(_ pending: Pending, reason: String) {
        if let ticket = pending.ticket {
            tickets[ticket.rawValue] = nil
        }
        let time = pending.record.time
        if var gap {
            gap.count += 1
            gap.to = time
            gap.reason = reason
            self.gap = gap
        } else {
            gap = Gap(count: 1, from: time, to: time, reason: reason)
        }
    }

    private func write(_ pending: Pending) throws {
        if let gap {
            try write(
                record(
                    .gap, by: .osmatesd, op: "gap",
                    detail: [
                        "count": AuditValue(gap.count), "from": AuditValue(gap.from), "to": AuditValue(gap.to),
                        "reason": AuditValue(gap.reason),
                    ]))
            self.gap = nil
        }
        var record = pending.record
        if let refers = pending.refers {
            record.ref = tickets[refers.rawValue]?.seq
        }
        try write(record)
        if let ticket = pending.ticket {
            tickets[ticket.rawValue]?.seq = seq
        }
    }

    private func write(_ record: AuditRecord) throws {
        guard let current else { throw AuditStoreError.failed("no file is open") }
        if retention.rotates(file: current.started, size: current.size, now: now()) {
            try rotate(found: "complete")
        }
        do {
            try append(record)
        } catch let error as AuditStoreError {
            switch error {
            case .moved, .changed: try rotate(found: error.description)
            case .failed: throw error
            }
            try append(record)
        }
        sinceHead += 1
        if retention.headDue(sinceHead: sinceHead, lastHead: lastHead, now: now()) {
            publishHead()
        }
    }

    private func append(_ record: AuditRecord) throws {
        var record = record
        record.seq = seq + 1
        record.prev = lastHash
        let (line, hash, written) = try AuditLine.encoded(record)
        try store.append(line)
        seq += 1
        lastHash = hash
        if let current {
            machines.add(written, to: current.name)
        }
        current?.size += UInt64(line.count)
    }

    // A logged head names a line a power cut cannot take (ADR-0098 point 9).
    private func publishHead() {
        guard let current else { return }
        let (head, heads) = (AuditHead(seq: seq, hash: lastHash, file: current.name), heads)
        store.whenDurable { heads.publish(head) }
        sinceHead = 0
        lastHead = now()
    }
}

public struct AuditSnapshot: Hashable, Sendable {
    public var file: String?
    public var length: UInt64
    public var head: AuditHead?
    public var time: Date
    public var removals: Int

    public init(file: String?, length: UInt64, head: AuditHead?, time: Date, removals: Int = 0) {
        self.file = file
        self.length = length
        self.head = head
        self.time = time
        self.removals = removals
    }
}
