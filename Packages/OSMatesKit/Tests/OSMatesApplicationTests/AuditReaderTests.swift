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
            now: { [clock] in clock.now })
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
}
