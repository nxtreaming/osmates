import Foundation
import OSMatesDomain
import Testing

// A recording's copy of its machine's egress log: the machine's records as the log writes them, the guest's strings
// capped again, within the budget, with the file's SHA-256 so far (ADR-0101 point 17).
@Suite struct EgressLogCopyTests {
    static let machine = VirtualMachineID()
    static let date = Date(timeIntervalSince1970: 1_800_000_000)

    static func record(_ name: String, machine: VirtualMachineID = machine) -> EgressRecord {
        var record = EgressRecord.dns(
            name, type: "A", decision: .refused, reason: .noRule, machine: machine, at: date)
        record.seq = 3
        return record
    }

    static func line(_ record: EgressRecord) throws -> Data {
        Data(try record.line().dropLast())
    }

    @Test func writesTheMachinesRecordsAsTheLogDoes() throws {
        var copy = EgressLogCopy(machine: Self.machine)
        let records = [Self.record("a.example"), Self.record("b.example")]
        let batch = copy.batch(of: try records.map(Self.line))
        #expect(batch.lines == 2 && batch.skipped == 0 && !batch.isCut)
        #expect(batch.data == (try records.map { try $0.line() }.reduce(Data(), +)))
        copy.wrote(batch)
        let next = copy.batch(of: [try Self.line(Self.record("c.example"))])
        copy.wrote(next)
        #expect(copy.lines == 3 && copy.bytes == UInt64(batch.data.count + next.data.count))
        #expect(copy.sha256 == AuditDigest.sha256Hex(batch.data + next.data))
    }

    // The log is a file another process of the person's may have written.
    @Test func leavesOutWhatIsNoRecordOfItsMachine() throws {
        let copy = EgressLogCopy(machine: Self.machine)
        let batch = copy.batch(of: [
            Data("not json".utf8), Data(#"{"type":"dns"}"#.utf8),
            try Self.line(Self.record("x", machine: VirtualMachineID())),
            try Self.line(Self.record("kept.example")),
        ])
        #expect(batch.lines == 1 && batch.skipped == 3)
        #expect(String(decoding: batch.data, as: UTF8.self).contains("kept.example"))
    }

    @Test func capsTheGuestsStringsAgain() throws {
        var record = Self.record("a.example")
        record.name = String(repeating: "n", count: 400)
        var credential = EgressRecord.credential(
            host: CredentialHost(name: "api.example.com", port: 443), method: "GET", target: "/v1",
            status: 200, credentials: ["github"], decision: .allowed, reason: .rule, bytesOut: 1, bytesIn: 2,
            redactions: 0, misplaced: [], machine: Self.machine, at: Self.date)
        credential.method = String(repeating: "M", count: 100)
        credential.target = "/" + String(repeating: "t", count: 1000)
        let batch = EgressLogCopy(machine: Self.machine).batch(of: [try Self.line(record), try Self.line(credential)])
        let written = try batch.data.split(separator: 0x0A).map { try EgressRecord.decode(line: $0) }
        #expect(written.map { $0.name?.utf8.count } == [EgressRecord.maximumName, "api.example.com".utf8.count])
        #expect(written[1].method?.utf8.count == EgressRecord.maximumMethod)
        #expect(written[1].target?.utf8.count == EgressRecord.maximumTarget)
    }

    @Test func stopsAtItsBudgetOnAWholeLine() throws {
        let line = try Self.line(Self.record("a.example"))
        var copy = EgressLogCopy(machine: Self.machine, limit: UInt64(2 * (line.count + 1) + 10))
        let batch = copy.batch(of: [line, line, line])
        #expect(batch.lines == 2 && batch.isCut)
        copy.wrote(batch)
        #expect(copy.room == 10)
        #expect(copy.batch(of: [line]).lines == 0 && copy.batch(of: [line]).isCut)
        #expect(EgressLogCopy(machine: Self.machine).limit == 64 << 20)
    }
}
