import Foundation
import OSMatesAPI
import OSMatesDomain
import OSMatesTesting
import Testing

// Every line an export holds meets the schema the reference publishes for the file, and only its own kind of line
// (ADR-0196).
@Suite struct AuditExportSchemaTests {
    static let date = Date(timeIntervalSince1970: 1_790_100_000)

    static func lines() throws -> [Data] {
        var prev = AuditLine.genesis
        var records: [Data] = []
        let samples = [
            AuditRecord(
                seq: 1, time: AuditRecord.time(date), type: .file, by: .osmatesd, detail: ["pid": 4242], prev: ""),
            AuditRecord(
                seq: 2, time: AuditRecord.time(date), type: .call,
                by: AuditActor(kind: .agent, session: "500@1", client: "Claude Code", clientKind: "team"),
                machine: AuditMachine(id: VirtualMachineID(), name: "dev"),
                tool: AuditToolCall(name: "vm_exec", call: "7"), op: "startJob", detail: ["argc": 2], prev: ""),
            AuditRecord(seq: 3, time: AuditRecord.time(date), type: .result, outcome: .ok, ref: 2, prev: ""),
        ]
        for var record in samples {
            record.prev = prev
            let (line, hash) = try AuditLine.encode(record)
            records.append(line.dropLast())
            prev = hash
        }
        let problem = AuditProblem(file: "f.jsonl", line: 2, seq: 2, kind: .changed, detail: "The line was changed.")
        return [
            try AuditExport.line(
                AuditExportHeader(
                    exported: date, since: date, until: date, after: 9, machine: "dev", client: "Claude Code",
                    version: "0.9.0")),
            try AuditExport.line(AuditExportHeader(exported: date, since: nil, until: date, version: "0.9.0")),
        ].map { $0.dropLast() } + records
            + [
                try AuditExport.line(
                    AuditExportEnd(
                        records: 3,
                        chain: AuditChainSummary(
                            checked: 3, first: 1, last: 3, prev: AuditLine.genesis, hash: AuditLine.genesis,
                            problems: 1,
                            problem: problem, pruned: [AuditSeqRange(first: 1, last: 4)]))),
                try AuditExport.line(AuditExportEnd(records: 0, chain: AuditChainSummary())),
            ].map { $0.dropLast() }
    }

    @Test func everyLineMeetsThePublishedSchema() throws {
        let file = try APIDocument.File.auditExport(in: .commandLine)
        #expect(file.name == "audit-export" && file.form == .lines)
        let validator = try SchemaValidator(file.schema)
        for line in try Self.lines() {
            let violations = try validator.violations(of: line, mode: .strict)
            #expect(violations.isEmpty, "\(String(decoding: line, as: UTF8.self)): \(violations)")
        }
    }

    @Test func aLineOfAnotherFileDoesNot() throws {
        let validator = try SchemaValidator(try APIDocument.File.auditExport(in: .commandLine).schema)
        for line in [#"{"type":"export"}"#, #"{"type":"exportEnd","records":1}"#, #"{"seq":1}"#] {
            #expect(try !validator.violations(of: Data(line.utf8), mode: .strict).isEmpty, "\(line)")
        }
    }
}
