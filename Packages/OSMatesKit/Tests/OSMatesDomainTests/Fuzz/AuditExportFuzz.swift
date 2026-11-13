import Foundation
import OSMatesTesting

@testable import OSMatesDomain

// An export `audit verify --against` reads back from wherever a collector kept it, which anyone who could write there
// may have made: its header, its lines and its end are counted and named within the file, a line that was written
// whole and unchanged reads as intact, and each problem names a line the file has (ADR-0103, ADR-0196).
enum AuditExportFuzz {
    static let target = FuzzTarget(
        name: "audit-export", maximumSize: 65536, words: [0, 1, 2, UInt64(Int64.max), UInt64.max],
        tokens: [
            #"{"type":"export","#, #""schema":"https://osmates.com/schemas/0/files/audit-export.json""#,
            #""exported":"2026-09-22T18:00:00.000Z""#, #""until":"2026-09-22T18:00:00.000Z""#, #""version":"0.9.0""#,
            #""machine":"dev""#, #""client":"Claude Code""#, #""after":"#, #"{"type":"exportEnd","#,
            #""records":"#, #""chain":{"checked":"#, #""problems":"#, #""first":"#, #""last":"#, #""prev":""#,
            #""hash":""#, #","hash":""#, #""seq":"#, #""type":"prune""#, #""type":"call""#, #""type":"file""#,
            String(repeating: "0", count: 64), "\n", "}", "\\u2028",
        ].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        let data = Data(bytes)
        let (lines, rest) = AuditLine.lines(of: data)
        let reading = AuditExportReading.read(data, name: "e.jsonl")
        let count = lines.count + (rest == nil ? 0 : 1)
        let body = lines.count - (reading.header == nil ? 0 : 1) - (reading.end == nil ? 0 : 1)
        guard reading.records == max(0, body) else {
            fatalError("audit-export: \(reading.records) records counted of \(body) lines between header and end")
        }
        guard reading.chain.checked == max(0, body) + (rest == nil ? 0 : 1) else {
            fatalError("audit-export: the check read \(reading.chain.checked) lines")
        }
        for problem in reading.problems where problem.file == "e.jsonl" {
            guard let line = problem.line, (1...max(1, count)).contains(line) else {
                fatalError("audit-export: a problem names line \(problem.line ?? 0) of a file of \(count) lines")
            }
        }
        // An export without a problem holds a run of records that follow each other, but where retention removed some.
        if reading.problems.isEmpty, let header = reading.header, !header.isFiltered, reading.chain.pruned == nil,
            let first = reading.chain.first, let last = reading.chain.last
        {
            guard last >= first, last - first == UInt64(reading.records - 1) else {
                fatalError("audit-export: records \(first) to \(last) in \(reading.records) lines without a problem")
            }
        }
    }

    static var seeds: [FuzzSeed] {
        let date = Date(timeIntervalSince1970: 1_790_100_000)
        var prev = AuditLine.genesis
        var lines: [Data] = []
        for (seq, type) in [(UInt64(1), AuditRecordType.file), (2, .call), (3, .result), (4, .prune)] {
            let detail: [String: AuditValue] = type == .prune ? ["first": 1, "last": 1, "file": "x.jsonl"] : [:]
            let record = AuditRecord(
                seq: seq, time: AuditRecord.time(date), type: type, by: .osmatesd, op: type.rawValue,
                detail: detail, ref: type == .result ? 2 : nil, prev: prev)
            guard let (line, hash) = try? AuditLine.encode(record) else { continue }
            lines.append(line)
            prev = hash
        }
        var check = AuditChainCheck()
        for (index, line) in lines.enumerated() {
            check.take(line.dropLast(), file: "t.jsonl", line: index + 1)
        }
        let header =
            (try? AuditExport.line(AuditExportHeader(exported: date, since: nil, until: date, version: "0.9.0")))
            ?? Data()
        let filtered =
            (try? AuditExport.line(
                AuditExportHeader(exported: date, since: date, until: date, after: 1, machine: "dev", version: "0.9.0")))
            ?? Data()
        let end = (try? AuditExport.line(AuditExportEnd(records: lines.count, chain: check.finish().summary))) ?? Data()
        let empty = (try? AuditExport.line(AuditExportEnd(records: 0, chain: AuditChainSummary()))) ?? Data()
        let whole = header + lines.reduce(Data(), +) + end
        return [
            FuzzSeed("export", [UInt8](whole)),
            FuzzSeed("filtered", [UInt8](filtered + lines[1] + end)),
            FuzzSeed("cut-short", [UInt8](whole.prefix(whole.count - 9))),
            FuzzSeed("no-header", [UInt8](lines.reduce(Data(), +))),
            FuzzSeed("empty", [UInt8](header + empty)),
        ]
    }
}
