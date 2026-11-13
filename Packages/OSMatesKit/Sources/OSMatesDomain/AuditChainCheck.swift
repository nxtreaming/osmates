import Foundation

// The chain check of a run of the trail's lines, read once in order, as an export reads a range of the trail or a
// reader reads an export (ADR-0196). Each problem names the file and line as `AuditChain.verify` does; it keeps no
// line, so a range of any length takes the same memory.
public struct AuditChainCheck: Sendable {
    // The problems it keeps; past them it counts.
    public static let maximumProblems = 1000
    // Holes it waits to compare with the `prune` records after them; past them a hole is a problem at once.
    static let maximumHoles = 256

    private struct Last {
        var seq: UInt64
        var hash: String
        var file: String
        var line: Int
        var changed: Bool
        var ordinal: Int
    }

    private struct Hole {
        var range: ClosedRange<UInt64>
        var problem: AuditProblem
        var ordinal: Int
    }

    private let after: AuditChainPoint?
    private let contiguous: Bool
    private var last: Last?
    private var summary = AuditChainSummary()
    private var problems: [(ordinal: Int, problem: AuditProblem)] = []
    private var count = 0
    private var holes: [Hole] = []
    private var pruned: [ClosedRange<UInt64>] = []
    private var ordinal = 0

    // `after` is the end of the range before, whose next record this one's first must be. A run that is not
    // contiguous, as a filtered export, checks each line's hash and the links of the records that follow each other.
    public init(after: AuditChainPoint? = nil, contiguous: Bool = true) {
        self.after = after
        self.contiguous = contiguous
    }

    // A line without its `\n`; `complete` is false for bytes after a file's last `\n`. The record, when it is one.
    @discardableResult
    public mutating func take(_ line: Data, file: String, line number: Int, complete: Bool = true) -> AuditRecord? {
        ordinal += 1
        summary.checked += 1
        guard complete else {
            add(
                AuditProblem(
                    file: file, line: number, kind: .incomplete, detail: "The line is incomplete: it has no end."))
            return nil
        }
        let parsed: AuditParsedLine
        switch AuditLine.parse(line) {
        case .failure:
            add(
                AuditProblem(
                    file: file, line: number, kind: .changed,
                    detail: "The line was changed: it is not a record of the trail."))
            return nil
        case .success(let line):
            parsed = line
        }
        let record = parsed.record
        if !parsed.intact {
            add(
                AuditProblem(
                    file: file, line: number, seq: record.seq, kind: .changed,
                    detail: "The line was changed: it does not hash to its hash."))
        }
        if record.type == .prune, record.outcome == nil, let first = record.detail["first"]?.integer,
            let lastSeq = record.detail["last"]?.integer, first >= 0, lastSeq >= first
        {
            pruned.append(UInt64(first)...UInt64(lastSeq))
        }
        if let before = last {
            // Seqs come from the lines: compared, never added to past the larger one.
            guard record.seq > before.seq else {
                add(
                    AuditProblem(
                        file: file, line: number, seq: record.seq, kind: .moved,
                        detail: "Record \(record.seq) is out of place, after record \(before.seq)."))
                return record
            }
            if record.seq - before.seq == 1 {
                if record.prev != before.hash, !before.changed {
                    add(
                        AuditProblem(
                            file: before.file, line: before.line, seq: before.seq, kind: .rewritten,
                            detail:
                                "The line was rewritten: its hash is right, but record \(record.seq) records another for it."
                        ), at: before.ordinal)
                }
            } else if contiguous {
                hole(
                    (before.seq + 1)...(record.seq - 1),
                    AuditProblem(
                        file: file, line: number, seq: before.seq + 1, kind: .missing,
                        detail: "\(AuditChain.records((before.seq + 1)...(record.seq - 1))) missing before it."))
            }
        } else {
            summary.first = record.seq
            summary.prev = record.prev
            if let after {
                check(record, file: file, line: number, after: after)
            }
        }
        last = Last(
            seq: record.seq, hash: parsed.hash, file: file, line: number, changed: !parsed.intact, ordinal: ordinal)
        summary.last = record.seq
        summary.hash = parsed.hash
        return record
    }

    // The first record of a range that goes on from the one before.
    private mutating func check(_ record: AuditRecord, file: String, line: Int, after: AuditChainPoint) {
        if record.seq <= after.seq {
            add(
                AuditProblem(
                    file: file, line: line, seq: record.seq, kind: .moved,
                    detail: "Record \(record.seq) is out of place: the export before ended with record \(after.seq)."))
        } else if record.seq - after.seq == 1 {
            if record.prev != after.hash {
                add(
                    AuditProblem(
                        file: file, line: line, seq: record.seq, kind: .notInChain,
                        detail:
                            "Record \(record.seq) records another hash for record \(after.seq) than the export before ended with."
                    ))
            }
        } else {
            hole(
                (after.seq + 1)...(record.seq - 1),
                AuditProblem(
                    file: file, line: line, seq: after.seq + 1, kind: .missing,
                    detail:
                        "\(AuditChain.records((after.seq + 1)...(record.seq - 1))) missing between the export before and it."
                ))
        }
    }

    private mutating func hole(_ range: ClosedRange<UInt64>, _ problem: AuditProblem) {
        guard holes.count < Self.maximumHoles else {
            add(problem)
            return
        }
        holes.append(Hole(range: range, problem: problem, ordinal: ordinal))
    }

    private mutating func add(_ problem: AuditProblem, at ordinal: Int? = nil) {
        count += 1
        if problems.count < Self.maximumProblems {
            problems.append((ordinal ?? self.ordinal, problem))
        }
    }

    // Holes a `prune` record of the run names are retention's; the rest are problems.
    public func finish() -> (summary: AuditChainSummary, problems: [AuditProblem]) {
        var check = self
        var excused: [ClosedRange<UInt64>] = []
        for hole in holes {
            if Self.covers(pruned, hole.range) {
                excused.append(hole.range)
            } else {
                check.add(hole.problem, at: hole.ordinal)
            }
        }
        let ordered = check.problems.sorted { $0.ordinal < $1.ordinal }.map(\.problem)
        var summary = check.summary
        summary.problems = check.count
        summary.problem = ordered.first
        summary.pruned = excused.isEmpty ? nil : excused.map(AuditSeqRange.init)
        return (summary, ordered)
    }

    static func covers(_ pruned: [ClosedRange<UInt64>], _ range: ClosedRange<UInt64>) -> Bool {
        var next = range.lowerBound
        for covered in pruned.sorted(by: { $0.lowerBound < $1.lowerBound }) where covered.contains(next) {
            guard covered.upperBound < range.upperBound else { return true }
            next = covered.upperBound + 1
        }
        return false
    }
}
