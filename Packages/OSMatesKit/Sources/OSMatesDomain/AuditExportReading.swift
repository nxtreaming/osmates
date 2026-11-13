import Foundation

// An export read back, as `audit verify --against` reads one a collector kept: its header, its records' own chain and
// its end, each problem named by the export's file and line (ADR-0196). The bytes are anyone's who could write the
// file, so nothing in them is trusted.
public struct AuditExportReading: Hashable, Sendable {
    public var header: AuditExportHeader?
    public var end: AuditExportEnd?
    // The lines between the header and the end, records or not.
    public var records: Int
    // The file's own records, checked as a run: each hash, and each link between records that follow each other.
    public var chain: AuditChainSummary
    public var problems: [AuditProblem]

    public static func read(_ data: Data, name: String) -> AuditExportReading {
        let (lines, rest) = AuditLine.lines(of: data)
        var reading = AuditExportReading(header: nil, end: nil, records: 0, chain: AuditChainSummary(), problems: [])
        var problems: [AuditProblem] = []
        let decoder = JSONDecoder()
        if let first = lines.first, let header = try? decoder.decode(AuditExportHeader.self, from: first) {
            reading.header = header
        } else {
            problems.append(
                AuditProblem(
                    file: name, line: 1, kind: .notInChain,
                    detail: "The file does not begin with an export's header, so it is no export of the trail."))
        }
        var body = lines.dropFirst(reading.header == nil ? 0 : 1)
        if rest == nil, let last = body.last, let end = try? decoder.decode(AuditExportEnd.self, from: last) {
            reading.end = end
            body = body.dropLast()
        } else {
            problems.append(
                AuditProblem(
                    file: name, line: max(1, lines.count + (rest == nil ? 0 : 1)), kind: .incomplete,
                    detail: "The export has no end: it was cut short."))
        }
        var check = AuditChainCheck(contiguous: !(reading.header?.isFiltered ?? false))
        for (offset, line) in body.enumerated() {
            check.take(line, file: name, line: body.startIndex + offset + 1)
        }
        reading.records = body.count
        if let rest {
            check.take(rest, file: name, line: lines.count + 1, complete: false)
        }
        let (chain, found) = check.finish()
        reading.chain = chain
        problems += found
        if let end = reading.end {
            problems += Self.compare(end, with: reading, name: name, line: lines.count)
        }
        reading.problems = problems
        return reading
    }

    // The end against the lines it closes: its count always, and its range only when no filter left records out.
    private static func compare(_ end: AuditExportEnd, with reading: AuditExportReading, name: String, line: Int)
        -> [AuditProblem]
    {
        var problems: [AuditProblem] = []
        if end.records != reading.records {
            problems.append(
                AuditProblem(
                    file: name, line: line, kind: .changed,
                    detail: "The end counts \(end.records) records, but the export holds \(reading.records)."))
        }
        let chain = end.chain
        if !(reading.header?.isFiltered ?? true), reading.records > 0,
            chain.first != reading.chain.first || chain.last != reading.chain.last || chain.prev != reading.chain.prev
                || chain.hash != reading.chain.hash
        {
            problems.append(
                AuditProblem(
                    file: name, line: line, kind: .changed,
                    detail: "The end names other first and last records than the export holds."))
        }
        if chain.problems > 0 {
            let first = chain.problem.map { " The first: \($0)" } ?? ""
            problems.append(
                AuditProblem(
                    file: name, line: line, seq: chain.problem?.seq, kind: chain.problem?.kind ?? .changed,
                    detail:
                        "When it was exported, the trail's check found \(chain.problems == 1 ? "a problem" : "\(chain.problems) problems")."
                        + first))
        }
        return problems
    }
}
