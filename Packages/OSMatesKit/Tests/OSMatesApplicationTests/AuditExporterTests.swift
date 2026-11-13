import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// An export of a range of the trail, read beside its writer as `audit show` reads it, its chain checked on the way
// (ADR-0196).
@Suite(.timeLimit(.minutes(1))) struct AuditExporterTests {
    let store = FakeAuditStore()
    let heads = FakeAuditHeads()
    let clock = TestClock()
    let trail: AuditTrail

    static let person = AuditActor(kind: .cli, session: "600@1")
    static let agent = AuditActor(kind: .agent, session: "500@1", client: "Claude Code", clientKind: "team")

    init() {
        let clock = clock
        trail = AuditTrail(
            store: store, heads: heads,
            identity: AuditTrail.Identity(build: "abc", version: "1.0", processIdentifier: 4242, account: "dat"),
            now: { clock.now })
    }

    var reader: AuditReader {
        let trail = trail
        return AuditReader(
            store: store, heads: heads, snapshot: { await trail.snapshot() }, now: { [clock] in clock.now })
    }

    func exporter() -> AuditExporter {
        AuditExporter(audit: reader, version: "0.9.0", now: { [clock] in clock.now })
    }

    // A call and its result a minute after the one before.
    func record(_ op: String, _ machine: String?, by actor: AuditActor = person) async throws {
        clock.advance(minutes: 1)
        let ticket = try await trail.begin(
            AuditCall(op: op, machine: machine.map { AuditMachine(name: $0) }), by: actor, tool: nil)
        await trail.end(ticket, .ok, detail: [:])
    }

    func export(_ request: AuditExportRequest) async throws -> (AuditExportResult, Data) {
        let writer = FakeAuditExportWriter()
        let result = try await exporter().export(request, to: writer)
        #expect(writer.finished && !writer.discarded)
        return (result, writer.data)
    }

    func body(_ data: Data) -> [Data] {
        Array(AuditLine.lines(of: data).lines.dropFirst().dropLast())
    }

    // The trail's own lines, in order.
    var stored: [Data] {
        store.auditFiles.flatMap { AuditLine.lines(of: $0.data).lines }
    }

    @Test func exportsARangeAsTheTrailStoresIt() async throws {
        await trail.open()
        try await record("info", "dev")
        let since = clock.now.addingTimeInterval(30)
        try await record("startMachine", "dev")
        try await record("stop", "dev")
        let until = clock.now.addingTimeInterval(30)
        try await record("deleteMachine", "dev")
        let (result, data) = try await export(AuditExportRequest(since: since, until: until))
        let lines = body(data)
        #expect(lines == Array(stored[3...6]), "the records from the second call to the third's result")
        #expect(result.records == 4 && result.chain.first == 4 && result.chain.last == 7)
        #expect(result.chain.problems == 0 && result.chain.checked == 4)
        let reading = AuditExportReading.read(data, name: "e.jsonl")
        #expect(reading.problems.isEmpty, "\(reading.problems)")
        #expect(reading.header?.since == AuditRecord.time(since) && reading.header?.until == AuditRecord.time(until))
        #expect(reading.header?.schema == "https://osmates.com/schemas/0/files/audit-export.json")
        #expect(reading.end?.chain == result.chain)
    }

    @Test func exportsTheWholeTrailUpToItsOwnStart() async throws {
        await trail.open()
        try await record("info", "dev")
        try await record("stop", "dev")
        let (result, data) = try await export(AuditExportRequest())
        #expect(body(data) == stored)
        #expect(result.chain.first == 1 && result.chain.prev == AuditLine.genesis && result.records == stored.count)
    }

    @Test func keepsAMachinesRecordsAndTheResultsOfItsCalls() async throws {
        await trail.open()
        try await record("info", "dev")
        try await record("info", "web")
        try await record("stop", "dev")
        let (result, data) = try await export(AuditExportRequest(machine: "dev"))
        let records = body(data).map { try? AuditLine.parse($0).get().record }
        #expect(records.map { $0?.op } == ["info", nil, "stop", nil])
        #expect(records.map { $0?.type } == [.call, .result, .call, .result])
        #expect(result.records == 4 && result.chain.checked == stored.count && result.chain.problems == 0)
        let reading = AuditExportReading.read(data, name: "e.jsonl")
        #expect(reading.header?.machine == "dev" && reading.problems.isEmpty, "\(reading.problems)")
    }

    @Test func keepsAClientsRecords() async throws {
        await trail.open()
        try await record("info", "dev", by: Self.agent)
        try await record("stop", "dev")
        try await record("screenshot", "web", by: Self.agent)
        let (_, data) = try await export(AuditExportRequest(client: "claude code"))
        let records = body(data).compactMap { try? AuditLine.parse($0).get().record }
        #expect(records.compactMap(\.op) == ["info", "screenshot"])
        #expect(records.count == 4)
    }

    @Test func namesTheFirstBadRecordWhileItExports() async throws {
        await trail.open()
        try await record("info", "dev")
        try await record("stop", "dev")
        let name = try #require(store.current)
        var data = try #require(store.files[name]?.data)
        let at = try #require(data.range(of: Data("\"op\":\"stop\"".utf8))).lowerBound + 7
        data[at] = UInt8(ascii: "x")
        store.setData(data, of: name)
        let (result, exported) = try await export(AuditExportRequest())
        #expect(result.chain.problems == 1)
        #expect(result.chain.problem?.kind == .changed && result.chain.problem?.file == name)
        #expect(result.chain.problem?.line == 4 && result.chain.problem?.seq == 4)
        #expect(body(exported).count == stored.count, "the changed line is exported too")
    }

    @Test func goesOnFromTheLastRecordOfTheExportBefore() async throws {
        await trail.open()
        try await record("info", "dev")
        let (first, _) = try await export(AuditExportRequest())
        let end = try #require(first.chain.end)
        try await record("stop", "dev")
        let (next, data) = try await export(AuditExportRequest(after: end))
        let records = body(data).compactMap { try? AuditLine.parse($0).get().record }
        #expect(records.first?.seq == end.seq + 1 && records.first?.prev == end.hash)
        #expect(next.chain.problems == 0 && next.chain.prev == end.hash)
        #expect(AuditExportReading.read(data, name: "e.jsonl").header?.after == end.seq)
        let wrong = AuditChainPoint(seq: end.seq, hash: String(repeating: "f", count: 64))
        let (rewritten, _) = try await export(AuditExportRequest(after: wrong))
        #expect(rewritten.chain.problem?.kind == .notInChain)
    }

    @Test func leavesNothingOfAnExportThatFails() async throws {
        await trail.open()
        try await record("info", "dev")
        store.failReads("the volume went away")
        let writer = FakeAuditExportWriter()
        await #expect(throws: (any Error).self) { try await exporter().export(AuditExportRequest(), to: writer) }
        #expect(writer.discarded && !writer.finished)
    }
}
