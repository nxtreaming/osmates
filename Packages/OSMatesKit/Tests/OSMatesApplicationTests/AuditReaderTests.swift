import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// The trail's reading requests, served beside its writer (ADR-0098 points 6, 10 and 11).
@Suite(.timeLimit(.minutes(1))) struct AuditReaderTests {
    let store = FakeAuditStore()
    let heads = FakeAuditHeads()
    let clock = TestClock()
    let trail: AuditTrail

    static let person = AuditActor(kind: .cli, session: "600@1")

    init() {
        let clock = clock
        trail = AuditTrail(
            store: store, heads: heads,
            identity: AuditTrail.Identity(build: "abc", version: "1.0", processIdentifier: 4242, account: "dat"),
            now: { clock.now })
    }

    func reader(snapshot: AuditSnapshot? = nil) -> AuditReader {
        let trail = trail
        return AuditReader(
            store: store, heads: heads, snapshot: { if let snapshot { snapshot } else { await trail.snapshot() } },
            now: { [clock] in clock.now }, poll: .milliseconds(10))
    }

    func record(_ op: String, _ machine: AuditMachine?) async throws {
        let ticket = try await trail.begin(AuditCall(op: op, machine: machine), by: Self.person, tool: nil)
        await trail.end(ticket, .ok, detail: [:])
    }

    func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !(try await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    // `dev` made, used by name and by identifier, then deleted; `other` beside it.
    func deletedMachine() async throws -> VirtualMachineID {
        await trail.open()
        var machine = MachineConfiguration(
            name: "dev", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
            account: GuestAccount(user: "dat"))
        machine.isEphemeral = true
        machine.creator = "claude-key"
        machine.origin = MachineOrigin(machine: VirtualMachineID(), name: "base")
        trail.note(.event(VirtualMachineEvent(sequence: 1, machine: machine.id, name: "dev", kind: .created), machine))
        try await eventually { store.records.count == 2 }
        try await record("info", AuditMachine(name: "dev"))
        try await record("screenshot", AuditMachine(id: machine.id))
        try await record("info", AuditMachine(name: "other"))
        trail.note(.event(VirtualMachineEvent(sequence: 2, machine: machine.id, name: "dev", kind: .deleted), nil))
        try await eventually { store.records.count == 9 }
        return machine.id
    }

    @Test func recordsWhileAVerifyRuns() async throws {
        await trail.open()
        try await record("info", AuditMachine(name: "dev"))
        store.holdReads()
        let verifying = Task { try await reader().verifyAudit() }
        try await eventually { store.waitingReads > 0 }
        let ticket = try await trail.begin(AuditCall(op: "deleteMachine"), by: Self.person, tool: nil)
        await trail.end(ticket, .ok, detail: [:])
        #expect(store.records.count == 5)
        store.releaseReads()
        let verification = try await verifying.value
        #expect(verification.problems.isEmpty, "\(verification.problems)")
        #expect(verification.last == 3)
    }

    @Test func readsTheCurrentFileUpToTheSnapshot() async throws {
        await trail.open()
        try await record("info", AuditMachine(name: "dev"))
        let snapshot = await trail.snapshot()
        try await record("info", AuditMachine(name: "dev"))
        let page = try await reader(snapshot: snapshot).auditRecords(AuditQuery())
        #expect(page.entries.count == 3)
        #expect(page.next == nil)
        let verification = try await reader(snapshot: snapshot).verifyAudit()
        #expect(verification.last == 3 && verification.problems.isEmpty, "\(verification.problems)")
    }

    @Test func findsADeletedMachinesRecordsByNameAndId() async throws {
        let id = try await deletedMachine()
        for query in ["dev", id.description] {
            let page = try await reader().auditRecords(AuditQuery(machine: query))
            let records = page.entries.compactMap { try? AuditLine.parse(Data($0.text.utf8)).get().record }
            #expect(records.compactMap(\.op) == ["created", "info", "screenshot", "deleted"], "\(query)")
        }
    }

    @Test func listsMachinesWithTheirDeletion() async throws {
        let id = try await deletedMachine()
        let machines = try await reader().auditMachines()
        let dev = try #require(machines.first { $0.id == id })
        #expect(dev.names == ["dev"] && dev.isEphemeral && dev.creator == "claude-key" && dev.origin == "base")
        #expect(dev.created != nil && dev.deleted != nil)
        #expect(dev.records == 4)
    }

    @Test func pagesWithinBounds() async throws {
        await trail.open()
        for _ in 0..<5 {
            try await record("info", AuditMachine(name: "dev"))
        }
        var query = AuditQuery(limit: 4)
        var seen: [AuditEntry] = []
        repeat {
            let page = try await reader().auditRecords(query)
            #expect(page.entries.count <= 4)
            seen += page.entries
            query.after = page.next
        } while query.after != nil
        #expect(seen.count == 11)
        #expect(Set(seen.map(\.line)).count == 11)
        await #expect(throws: ServiceError.self) { try await reader().auditRecords(AuditQuery(limit: 0)) }
        await #expect(throws: ServiceError.self) { try await reader().auditRecords(AuditQuery(limit: 1001)) }
    }

    @Test func returnsRawLinesBySeqRange() async throws {
        await trail.open()
        for _ in 0..<3 {
            try await record("info", AuditMachine(name: "dev"))
        }
        let page = try await reader().auditRecords(AuditQuery(seqs: 3...5))
        let lines = AuditLine.lines(of: store.files[store.names[0]]?.data ?? Data()).lines
        #expect(page.entries.map(\.text) == lines[2...4].map { String(decoding: $0, as: UTF8.self) })
    }

    @Test func verifiesAgainstTheTrailsHeadAndTheLoggedOnes() async throws {
        await trail.open()
        try await record("info", AuditMachine(name: "dev"))
        heads.log(
            heads.published.map {
                AuditHead(seq: $0.seq, hash: $0.hash, file: $0.file, source: .systemLog(date: clock.now, pid: 4242))
            })
        let verification = try await reader().verifyAudit()
        #expect(verification.problems.isEmpty, "\(verification.problems)")
        #expect(verification.headsChecked == 2 && verification.headsMatched == 2)

        heads.log([
            AuditHead(
                seq: 2, hash: String(repeating: "f", count: 64), file: store.names[0],
                source: .systemLog(date: clock.now, pid: 4242))
        ])
        let mismatched = try await reader().verifyAudit()
        #expect(mismatched.problems.map(\.kind) == [.headMismatch])
    }

    // A head logged after the snapshot names records past what was read; one logged before still counts.
    @Test func comparesOnlyHeadsLoggedUpToTheSnapshot() async throws {
        await trail.open()
        try await record("info", AuditMachine(name: "dev"))
        let snapshot = await trail.snapshot()
        clock.advance(minutes: 1)
        try await record("info", AuditMachine(name: "dev"))
        let later = try #require(await trail.snapshot().head)
        func logged(at date: Date) -> AuditHead {
            AuditHead(seq: later.seq, hash: later.hash, file: later.file, source: .systemLog(date: date, pid: 4242))
        }
        heads.log([logged(at: clock.now)])
        let verification = try await reader(snapshot: snapshot).verifyAudit()
        #expect(verification.problems.isEmpty, "\(verification.problems)")
        #expect(verification.headsChecked == 1)

        heads.log([logged(at: snapshot.time)])
        let missing = try await reader(snapshot: snapshot).verifyAudit()
        #expect(missing.problems.map(\.kind) == [.missing], "\(missing.problems)")
    }

    // Retention removes a file while verify reads it: verify reads again from a new snapshot.
    @Test func verifiesAgainWhenRetentionRemovedAFileMeanwhile() async throws {
        await trail.open()
        try await record("info", AuditMachine(name: "dev"))
        let old = try #require(store.names.first)
        store.holdReads()
        let verifying = Task { try await reader().verifyAudit() }
        try await eventually { store.waitingReads > 0 }
        clock.advance(minutes: 91 * 24 * 60)
        try await record("info", AuditMachine(name: "dev"))
        #expect(!store.names.contains(old))
        store.releaseReads()
        let verification = try await verifying.value
        #expect(verification.problems.isEmpty, "\(verification.problems)")
        #expect(verification.prunes.map(\.file) == [old])
    }

    // A throwaway run names its source: its call, result and end are the source's records.
    @Test func findsARunsCallResultAndEndUnderItsSource() async throws {
        await trail.open()
        let ticket = try await trail.begin(
            AuditCall(op: "run", machine: AuditMachine(name: "dev"), startsJob: true), by: Self.person, tool: nil)
        let status = JobStatus(id: JobID(), kind: .run, summary: "", machine: "dev", state: .succeeded)
        await trail.end(ticket, .ok, detail: ["job": AuditValue(status.id.description)])
        await trail.jobEnded(status, ticket: ticket)
        try await record("info", AuditMachine(name: "other"))
        let page = try await reader().auditRecords(AuditQuery(machine: "dev"))
        let records = page.entries.compactMap { try? AuditLine.parse(Data($0.text.utf8)).get().record }
        #expect(records.map(\.type) == [.call, .result, .job], "\(records)")
        #expect(records.dropFirst().allSatisfy { $0.ref == records.first?.seq })
    }

    @Test func notesThatTheSystemLogCouldNotBeRead() async throws {
        await trail.open()
        heads.fail("log show exited 1: Must be admin to run 'stream' or 'show' command")
        let verification = try await reader().verifyAudit()
        #expect(verification.problems.isEmpty)
        #expect(verification.notes.contains { $0.contains("Must be admin") }, "\(verification.notes)")
        #expect(verification.headsChecked == 1)
    }

    // MARK: - Pages newest first, cursors that seek, and waits (ADR-0107 point 8)

    static func seq(_ entry: AuditEntry) -> UInt64? {
        try? AuditLine.parse(Data(entry.text.utf8)).get().record.seq
    }

    // The line a cursor or an entry names, as the file holds it.
    func line(_ number: Int, of file: String) -> String? {
        let lines = AuditLine.lines(of: store.files[file]?.data ?? Data()).lines
        return lines.indices.contains(number - 1) ? String(decoding: lines[number - 1], as: UTF8.self) : nil
    }

    // Three files, a day apart, each with its records.
    func threeFiles() async throws {
        await trail.open()
        for day in 0..<3 {
            if day > 0 {
                clock.advance(minutes: 24 * 60)
            }
            try await record("info", AuditMachine(name: "dev"))
            try await record("screenshot", AuditMachine(name: "dev"))
        }
        try #require(store.names.count == 3)
    }

    @Test func pagesTheNewestRecordsFirstAcrossFiles() async throws {
        try await threeFiles()
        var query = AuditQuery(newestFirst: true, limit: 2)
        var entries: [AuditEntry] = []
        var pages = 0
        repeat {
            let page = try await reader().auditRecords(query)
            #expect(page.entries.count <= 2)
            #expect((page.end != nil) == (query.before == nil))
            entries += page.entries
            query.before = page.next
            pages += 1
        } while query.before != nil
        #expect(entries.compactMap(Self.seq) == store.records.map(\.seq).reversed())
        #expect(entries.allSatisfy { line($0.line, of: $0.file) == $0.text })
        #expect(pages == (store.records.count + 1) / 2)
    }

    @Test func seeksInsteadOfRereading() async throws {
        await trail.open()
        for _ in 0..<6 {
            try await record("info", AuditMachine(name: "dev"))
        }
        let file = try #require(store.current)
        let size = try #require(store.files[file]?.data.count)
        let first = try await reader().auditRecords(AuditQuery(limit: 4))
        let after = try #require(first.next)
        store.resetReads()
        let forward = try await reader().auditRecords(AuditQuery(after: after))
        #expect(store.bytesRead[file] == size - Int(after.offset) + 1)
        #expect(store.listings == 0)
        #expect(forward.entries.first?.line == after.line + 1)

        let newest = try await reader().auditRecords(AuditQuery(newestFirst: true, limit: 4))
        let before = try #require(newest.next)
        store.resetReads()
        let older = try await reader().auditRecords(AuditQuery(newestFirst: true, before: before, limit: 4))
        #expect((store.bytesRead[file] ?? 0) <= Int(before.offset) + 1)
        #expect(older.entries.first?.line == before.line - 1)
        #expect(store.listings == 0)
    }

    @Test func stopsTheNewestFirstAtSince() async throws {
        await trail.open()
        try await record("info", AuditMachine(name: "dev"))
        clock.advance(minutes: 10)
        let since = clock.now
        try await record("screenshot", AuditMachine(name: "dev"))
        let page = try await reader().auditRecords(AuditQuery(since: since, newestFirst: true))
        let records = page.entries.compactMap { try? AuditLine.parse(Data($0.text.utf8)).get().record }
        #expect(records.contains { $0.op == "screenshot" } && !records.contains { $0.op == "info" }, "\(records)")
        #expect(records.allSatisfy { ($0.date ?? .distantPast) >= since })
        #expect(page.next == nil)
    }

    // A file's name gives its start in whole seconds: one that began within the second of `since`, but after it, does
    // not end the walk before the file that holds records at or after `since`.
    @Test func entersTheFileBeforeOneThatBeganWithinTheSecond() async throws {
        await trail.open()
        clock.advance(minutes: 0.6 / 60)
        try await record("info", AuditMachine(name: "dev"))
        await trail.close()
        clock.advance(minutes: 0.2 / 60)
        let restarted = AuditTrail(
            store: store, heads: heads,
            identity: AuditTrail.Identity(build: "abc", version: "1.0", processIdentifier: 4243, account: "dat"),
            now: { [clock] in clock.now })
        await restarted.open()
        try #require(store.names.count == 2)
        let since = Date(timeIntervalSince1970: 2_000_000_000.5)
        let reader = AuditReader(
            store: store, heads: heads, snapshot: { await restarted.snapshot() }, now: { [clock] in clock.now },
            poll: .milliseconds(10))
        let page = try await reader.auditRecords(AuditQuery(since: since, newestFirst: true))
        let records = page.entries.compactMap { try? AuditLine.parse(Data($0.text.utf8)).get().record }
        #expect(records.contains { $0.op == "info" }, "\(records.map(\.op))")
        #expect(records.allSatisfy { ($0.date ?? .distantPast) >= since })
    }

    @Test func endsWithTheTrailsEndEvenWhenEmpty() async throws {
        await trail.open()
        try await record("info", AuditMachine(name: "dev"))
        let file = try #require(store.current)
        let data = try #require(store.files[file]?.data)
        let page = try await reader().auditRecords(
            AuditQuery(since: clock.now.addingTimeInterval(60), newestFirst: true))
        #expect(page.entries.isEmpty && page.next == nil)
        #expect(
            page.end
                == AuditCursor(file: file, line: AuditLine.lines(of: data).lines.count, offset: UInt64(data.count)))
        let forward = try await reader().auditRecords(AuditQuery(after: page.end))
        #expect(forward.entries.isEmpty && forward.end == page.end)
    }

    @Test func refusesAFilterNewestFirst() async throws {
        await trail.open()
        for query in [AuditQuery(machine: "dev", newestFirst: true), AuditQuery(session: "600@1", newestFirst: true)] {
            await #expect(throws: ServiceError.self) { try await reader().auditRecords(query) }
        }
    }

    @Test func refusesMixedCursors() async throws {
        await trail.open()
        let cursor = AuditCursor(file: try #require(store.current), line: 1, offset: 0)
        for query in [
            AuditQuery(before: cursor), AuditQuery(after: cursor, newestFirst: true),
            AuditQuery(newestFirst: true, wait: .seconds(1)), AuditQuery(wait: .seconds(1)),
            AuditQuery(until: clock.now, newestFirst: true),
        ] {
            await #expect(throws: ServiceError.self) { try await reader().auditRecords(query) }
        }
    }

    @Test func refusesACursorNotAtALine() async throws {
        await trail.open()
        try await record("info", AuditMachine(name: "dev"))
        let file = try #require(store.current)
        let cursor = AuditCursor(file: file, line: 1, offset: 3)
        await #expect(throws: ServiceError.self) { try await reader().auditRecords(AuditQuery(after: cursor)) }
        await #expect(throws: ServiceError.self) {
            try await reader().auditRecords(AuditQuery(newestFirst: true, before: cursor))
        }
    }

    // A line that is no record, inside the walk, stays whatever the bounds: it is what Activity flags.
    @Test func keepsALineThatIsNoRecordWithinSince() async throws {
        await trail.open()
        let since = clock.now
        try await record("info", AuditMachine(name: "dev"))
        try await record("info", AuditMachine(name: "dev"))
        await trail.close()
        let file = try #require(store.names.first)
        var lines = AuditLine.lines(of: store.files[file]?.data ?? Data()).lines
        lines.insert(Data("not a record".utf8), at: 2)
        store.setData(lines.reduce(Data()) { $0 + $1 + Data([0x0A]) }, of: file)
        let page = try await reader().auditRecords(AuditQuery(since: since, newestFirst: true))
        #expect(page.entries.contains { $0.text == "not a record" && $0.line == 3 })
        #expect(page.entries.allSatisfy { line($0.line, of: $0.file) == $0.text })
    }

    @Test func readsNewestFirstUpToTheSnapshot() async throws {
        await trail.open()
        try await record("info", AuditMachine(name: "dev"))
        let snapshot = await trail.snapshot()
        try await record("screenshot", AuditMachine(name: "dev"))
        let page = try await reader(snapshot: snapshot).auditRecords(AuditQuery(newestFirst: true))
        #expect(page.entries.first.flatMap(Self.seq) == snapshot.head?.seq)
        #expect(page.end?.offset == snapshot.length)
    }

    // Lines of 100 KiB, which are no records, past the page's 4 MiB.
    @Test func honoursTheByteBoundNewestFirst() async throws {
        let name = AuditFile.name(first: 1, at: clock.now)
        let long = Data(repeating: UInt8(ascii: "x"), count: 100 << 10)
        store.setData((0..<60).reduce(Data()) { data, _ in data + long + Data([0x0A]) }, of: name)
        let snapshot = AuditSnapshot(file: nil, length: 0, head: nil, time: clock.now)
        var query = AuditQuery(newestFirst: true)
        var count = 0
        repeat {
            let page = try await reader(snapshot: snapshot).auditRecords(query)
            #expect(page.entries.reduce(0) { $0 + $1.text.utf8.count } <= AuditQuery.maximumBytes)
            #expect(!page.entries.isEmpty)
            count += page.entries.count
            query.before = page.next
        } while query.before != nil
        #expect(count == 60)
    }

    @Test func skipsFilesBelowTheSeqsLowerBound() async throws {
        try await threeFiles()
        let names = store.names
        let last = try #require(AuditFile.firstSeq(of: names[2]))
        store.resetReads()
        let page = try await reader().auditRecords(AuditQuery(seqs: last...AuditRecord.maximumSeq))
        #expect(page.entries.first.flatMap(Self.seq) == last)
        #expect(store.bytesRead[names[0]] == nil && store.bytesRead[names[1]] == nil)
        store.resetReads()
        _ = try await reader().auditRecords(AuditQuery(seqs: 1...(last - 1), newestFirst: true))
        #expect(store.bytesRead[names[2]] == nil)
    }

    @Test func stopsAForwardPageAfterUntil() async throws {
        await trail.open()
        try await record("info", AuditMachine(name: "dev"))
        let until = clock.now
        clock.advance(minutes: 10)
        try await record("screenshot", AuditMachine(name: "dev"))
        let page = try await reader().auditRecords(AuditQuery(until: until))
        let records = page.entries.compactMap { try? AuditLine.parse(Data($0.text.utf8)).get().record }
        #expect(!records.contains { $0.op == "screenshot" })
        #expect(records.contains { $0.op == "info" })
        #expect(page.next == nil && page.end == nil)
    }

    @Test func waitsForTheNextRecord() async throws {
        await trail.open()
        try await record("info", AuditMachine(name: "dev"))
        let end = try #require(try await reader().auditRecords(AuditQuery(newestFirst: true, limit: 1)).end)
        let reader = reader()
        let start = ContinuousClock.now
        let waiting = Task { try await reader.auditRecords(AuditQuery(after: end, wait: .seconds(20))) }
        try await Task.sleep(for: .milliseconds(100))
        try await record("screenshot", AuditMachine(name: "dev"))
        let page = try await waiting.value
        #expect(ContinuousClock.now - start < .seconds(10))
        let records = page.entries.compactMap { try? AuditLine.parse(Data($0.text.utf8)).get().record }
        #expect(records.first?.op == "screenshot")
        // The reader can wake between the call's line and its result's; the rest follows from the page's end.
        let pageEnd = try #require(page.end)
        let rest = try await reader.auditRecords(AuditQuery(after: pageEnd))
        #expect(page.entries.count + rest.entries.count == 2)
        #expect(rest.end?.offset == UInt64(store.files[end.file]?.data.count ?? 0))
    }

    @Test func answersAtTheWaitsEndWithNothing() async throws {
        await trail.open()
        try await record("info", AuditMachine(name: "dev"))
        let end = try #require(try await reader().auditRecords(AuditQuery(newestFirst: true, limit: 1)).end)
        let start = ContinuousClock.now
        let page = try await reader().auditRecords(AuditQuery(after: end, wait: .milliseconds(300)))
        #expect(ContinuousClock.now - start >= .milliseconds(300))
        #expect(page.entries.isEmpty && page.next == nil && page.end == end)
    }

    @Test func refusesAWaitOver30Seconds() async throws {
        await trail.open()
        let cursor = AuditCursor(file: try #require(store.current), line: 1, offset: 0)
        await #expect(throws: ServiceError.self) {
            try await reader().auditRecords(AuditQuery(after: cursor, wait: .seconds(31)))
        }
        await #expect(throws: ServiceError.self) {
            try await reader().auditRecords(AuditQuery(machine: "dev", after: cursor, wait: .seconds(1)))
        }
    }

    @Test func listsNamesWithoutReading() async throws {
        try await threeFiles()
        store.resetReads()
        _ = try await reader().auditRecords(AuditQuery(newestFirst: true, limit: 1))
        #expect(store.listings == 0)
        #expect(store.bytesRead.keys.sorted() == [store.names[2]])
    }
}
