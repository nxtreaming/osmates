import Foundation

// A file of the trail, or of a kept copy, by its name.
public struct AuditFile: Hashable, Sendable {
    public var name: String
    public var data: Data

    public init(name: String, data: Data) {
        self.name = name
        self.data = data
    }

    // `<first seq, 12 digits>-<UTC start>.jsonl`, read in seq order whatever the clock said (ADR-0098 point 5).
    public static func name(first seq: UInt64, at date: Date) -> String {
        let digits = String(seq)
        let time = date.formatted(Date.ISO8601FormatStyle()).replacingOccurrences(of: ":", with: "-")
        return String(repeating: "0", count: max(0, 12 - digits.count)) + digits + "-" + time + ".jsonl"
    }

    public static func firstSeq(of name: String) -> UInt64? {
        guard name.hasSuffix(".jsonl"), let dash = name.firstIndex(of: "-"), name[..<dash].isASCIIDigits() else {
            return nil
        }
        return UInt64(name[..<dash])
    }

    // When the file began, as its name says; a clock set back makes it a guess.
    public static func start(of name: String) -> Date? {
        guard name.hasSuffix(".jsonl"), let dash = name.firstIndex(of: "-") else { return nil }
        let stamp = name[name.index(after: dash)...].dropLast(".jsonl".count)
        guard let time = stamp.firstIndex(of: "T") else { return nil }
        let text = String(stamp[..<time]) + stamp[time...].replacingOccurrences(of: "-", with: ":")
        return try? Date.ISO8601FormatStyle().parse(text)
    }

    public static func ordered(_ names: [String]) -> [String] {
        names.sorted { (firstSeq(of: $0) ?? .max, $0) < (firstSeq(of: $1) ?? .max, $1) }
    }
}

// A record's seq and hash as something outside the files keeps it (ADR-0098 point 9).
public struct AuditHead: Codable, Hashable, Sendable {
    public enum Source: Codable, Hashable, Sendable {
        case osmatesd
        case systemLog(date: Date, pid: Int32)
    }

    public var seq: UInt64
    public var hash: String
    public var file: String
    public var source: Source

    public init(seq: UInt64, hash: String, file: String, source: Source = .osmatesd) {
        self.seq = seq
        self.hash = hash
        self.file = file
        self.source = source
    }

    // What osmatesd logs, and what a reader of the log parses back.
    public var message: String {
        "audit head \(seq) \(hash) \(file)"
    }

    public init?(message: String, source: Source) {
        let parts = message.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 5, parts[0] == "audit", parts[1] == "head", parts[2].isASCIIDigits(),
            let seq = UInt64(parts[2]),
            parts[3].utf8.count == 64, AuditFile.firstSeq(of: String(parts[4])) != nil
        else { return nil }
        self.init(seq: seq, hash: String(parts[3]), file: String(parts[4]), source: source)
    }
}

public struct AuditProblem: Codable, Hashable, Sendable, CustomStringConvertible {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        case changed, rewritten, missing, repeated, moved, incomplete, fileMissing, notInChain, headMismatch,
            unnamedWriter, prunedTooEarly, differsFromTrail, missingFromTrail
    }

    public var file: String
    // 1-based; one past the last line for what is missing after it.
    public var line: Int?
    public var seq: UInt64?
    public var kind: Kind
    public var detail: String

    public init(file: String, line: Int?, seq: UInt64? = nil, kind: Kind, detail: String) {
        self.file = file
        self.line = line
        self.seq = seq
        self.kind = kind
        self.detail = detail
    }

    public var description: String {
        (line.map { "\(file) line \($0)" } ?? file) + ": " + detail
    }
}

public struct AuditPruneNote: Codable, Hashable, Sendable {
    public var file: String
    public var first: UInt64
    public var last: UInt64
    public var time: String
    public var reason: String
}

public struct AuditGapNote: Codable, Hashable, Sendable {
    public var count: Int64
    public var from: String
    public var to: String
    public var reason: String
}

public struct AuditHeadSummary: Codable, Hashable, Sendable {
    public var seq: UInt64
    public var hash: String
    public var file: String
    public var line: Int
}

public struct AuditVerification: Codable, Hashable, Sendable {
    public var files: Int
    public var first: UInt64?
    public var last: UInt64?
    public var from: String?
    public var to: String?
    public var head: AuditHeadSummary?
    public var problems: [AuditProblem]
    public var prunes: [AuditPruneNote]
    public var gaps: [AuditGapNote]
    // Heads compared with the record of their seq, and those that fell in records retention removed.
    public var headsChecked: Int
    public var headsMatched: Int
    public var headsPruned: Int
    public var notes: [String]

    public var pruned: [ClosedRange<UInt64>] {
        prunes.map { $0.first...max($0.first, $0.last) }
    }
}

// Checks a trail's lines, files and heads, and a kept copy against it, and names the line of each problem
// (ADR-0098 point 11).
public enum AuditChain {
    // Retention never removes the last 14 days (ADR-0098 point 8).
    public static let spared: TimeInterval = 14 * 24 * 60 * 60

    private struct Position: Hashable {
        var file: String
        var line: Int
    }

    private struct Line {
        var position: Position
        var raw: Data
        var parsed: Result<AuditParsedLine, AuditLineProblem>
        var complete: Bool
    }

    private static func lines(of file: AuditFile) -> [Line] {
        let (lines, rest) = AuditLine.lines(of: file.data)
        var result = lines.enumerated().map { index, raw in
            Line(
                position: Position(file: file.name, line: index + 1), raw: raw, parsed: AuditLine.parse(raw),
                complete: true)
        }
        if let rest {
            result.append(
                Line(
                    position: Position(file: file.name, line: lines.count + 1), raw: rest,
                    parsed: .failure(.incomplete), complete: false))
        }
        return result
    }

    // A kept copy may begin at any file: the files before its first are not asked for.
    public static func verify(
        _ files: [AuditFile], heads: [AuditHead], now: Date, startsAnywhere: Bool = false
    ) -> AuditVerification {
        let byName = Dictionary(files.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let names = AuditFile.ordered(Array(byName.keys))
        let read = names.compactMap { name in byName[name].map { (name: name, lines: lines(of: $0)) } }
        var verification = AuditVerification(
            files: names.count, problems: [], prunes: [], gaps: [], headsChecked: 0, headsMatched: 0, headsPruned: 0,
            notes: [])

        var present = Set<UInt64>()
        var pids = Set<Int64>()
        var foundIncomplete = Set<String>()
        for (_, lines) in read {
            for line in lines {
                guard case .success(let parsed) = line.parsed else { continue }
                let record = parsed.record
                present.insert(record.seq)
                switch record.type {
                case .file:
                    if let pid = record.detail["pid"]?.integer {
                        pids.insert(pid)
                    }
                    if record.detail["found"]?.string == "incomplete", let previous = record.detail["previous"]?.string
                    {
                        foundIncomplete.insert(previous)
                    }
                case .prune:
                    // A file still here was not removed, as when its removal failed after the record.
                    if let file = record.detail["file"]?.string, byName[file] == nil,
                        let first = record.detail["first"]?.integer, let last = record.detail["last"]?.integer
                    {
                        verification.prunes.append(
                            AuditPruneNote(
                                file: file, first: UInt64(max(0, first)), last: UInt64(max(0, last)),
                                time: record.time, reason: record.detail["reason"]?.string ?? ""))
                    }
                case .gap:
                    verification.gaps.append(
                        AuditGapNote(
                            count: record.detail["count"]?.integer ?? 0, from: record.detail["from"]?.string ?? "",
                            to: record.detail["to"]?.string ?? "", reason: record.detail["reason"]?.string ?? ""))
                default:
                    break
                }
            }
        }
        let pruned = verification.pruned
        let prunedFiles = Set(verification.prunes.map(\.file))
        func isPruned(_ range: ClosedRange<UInt64>) -> Bool {
            var next = range.lowerBound
            for covered in pruned.sorted(by: { $0.lowerBound < $1.lowerBound }) where covered.contains(next) {
                guard covered.upperBound < range.upperBound else { return true }
                next = covered.upperBound + 1
            }
            return false
        }

        var problems: [AuditProblem] = []
        var seen: [UInt64: (position: Position, hash: String)] = [:]
        var last: (seq: UInt64, hash: String, position: Position, changed: Bool, time: String)?
        var first: (seq: UInt64, time: String)?
        for (index, (name, lines)) in read.enumerated() {
            guard !lines.isEmpty else {
                problems.append(AuditProblem(file: name, line: 1, kind: .incomplete, detail: "The file is empty."))
                continue
            }
            for line in lines {
                let position = line.position
                let parsed: AuditParsedLine
                switch line.parsed {
                case .failure where !line.complete:
                    guard !foundIncomplete.contains(name) else {
                        verification.notes.append(
                            "\(name) line \(position.line) is incomplete, as osmatesd found it when it began the next file."
                        )
                        continue
                    }
                    problems.append(
                        AuditProblem(
                            file: name, line: position.line, kind: .incomplete,
                            detail: "The line is incomplete: it has no end."))
                    continue
                case .failure:
                    problems.append(
                        AuditProblem(
                            file: name, line: position.line, kind: .changed,
                            detail: "The line was changed: it is not a record of the trail."))
                    continue
                case .success(let line):
                    parsed = line
                }
                let record = parsed.record
                if !parsed.intact {
                    problems.append(
                        AuditProblem(
                            file: name, line: position.line, seq: record.seq, kind: .changed,
                            detail: "The line was changed: it does not hash to its hash."))
                }
                if position.line == 1 {
                    if record.type != .file {
                        problems.append(
                            AuditProblem(
                                file: name, line: 1, seq: record.seq, kind: .notInChain,
                                detail:
                                    "The file does not begin with a file record, so it does not belong to the trail."))
                    } else if let previous = record.detail["previous"]?.string, !(startsAnywhere && index == 0) {
                        let expected = index > 0 ? read[index - 1].name : nil
                        if previous != expected, !prunedFiles.contains(previous) {
                            problems.append(
                                byName[previous] == nil
                                    ? AuditProblem(
                                        file: previous, line: nil, kind: .fileMissing,
                                        detail: "The file is missing; \(name) follows it.")
                                    : AuditProblem(
                                        file: name, line: 1, seq: record.seq, kind: .notInChain,
                                        detail: "The file follows \(previous), not the file before it."))
                        }
                    }
                }
                if let previousSeen = seen[record.seq] {
                    let kind: AuditProblem.Kind = previousSeen.hash == parsed.hash ? .repeated : .moved
                    problems.append(
                        AuditProblem(
                            file: name, line: position.line, seq: record.seq, kind: kind,
                            detail: kind == .repeated
                                ? "Record \(record.seq) is repeated; it is also \(previousSeen.position.file) line \(previousSeen.position.line)."
                                : "Record \(record.seq) is out of place; another record \(record.seq) is \(previousSeen.position.file) line \(previousSeen.position.line)."
                        ))
                    continue
                }
                if let before = last {
                    // Seqs come from the files: compared, never added to past the larger one.
                    if record.seq > before.seq, record.seq - before.seq == 1 {
                        if record.prev != before.hash, !before.changed {
                            problems.append(
                                AuditProblem(
                                    file: before.position.file, line: before.position.line, seq: before.seq,
                                    kind: .rewritten,
                                    detail:
                                        "The line was rewritten: its hash is right, but record \(record.seq) records another for it."
                                ))
                        }
                    } else if record.seq > before.seq {
                        // A hole retention made, or of records moved elsewhere and named there, is no deletion.
                        let expected = before.seq + 1
                        let hole = expected...(record.seq - 1)
                        if !isPruned(hole), !hole.allSatisfy(present.contains) {
                            problems.append(
                                position.line == 1 && record.type == .file
                                    ? AuditProblem(
                                        file: before.position.file, line: before.position.line + 1, seq: expected,
                                        kind: .missing,
                                        detail:
                                            "\(Self.records(hole)) missing after line \(before.position.line); \(name) follows record \(record.seq - 1)."
                                    )
                                    : AuditProblem(
                                        file: name, line: position.line, seq: expected, kind: .missing,
                                        detail: "\(Self.records(hole)) missing before it; lines were deleted."))
                        }
                    } else {
                        problems.append(
                            AuditProblem(
                                file: name, line: position.line, seq: record.seq, kind: .moved,
                                detail: "Record \(record.seq) is out of place, after record \(before.seq)."))
                        continue
                    }
                } else if record.seq > 1 {
                    // A previous file the record names is missing or out of the chain, as said above.
                    let hole = 1...(record.seq - 1)
                    if !startsAnywhere, !isPruned(hole), record.detail["previous"]?.string == nil {
                        problems.append(
                            AuditProblem(
                                file: name, line: position.line, seq: 1, kind: .missing,
                                detail: "\(Self.records(hole)) missing before it."))
                    }
                } else if record.prev != AuditLine.genesis {
                    problems.append(
                        AuditProblem(
                            file: name, line: position.line, seq: record.seq, kind: .notInChain,
                            detail: "The trail's first record does not begin the chain."))
                }
                seen[record.seq] = (position, parsed.hash)
                last = (record.seq, parsed.hash, position, !parsed.intact, record.time)
                if first == nil {
                    first = (record.seq, record.time)
                }
            }
        }
        verification.first = first?.seq
        verification.from = first?.time
        verification.last = last?.seq
        verification.to = last?.time
        if let last {
            verification.head = AuditHeadSummary(
                seq: last.seq, hash: last.hash, file: last.position.file, line: last.position.line)
        }

        for head in heads {
            verification.headsChecked += 1
            let source = Self.describe(head.source)
            if case .systemLog(_, let pid) = head.source, !pids.contains(Int64(pid)) {
                problems.append(
                    AuditProblem(
                        file: head.file, line: nil, seq: head.seq, kind: .unnamedWriter,
                        detail: "\(source) logged record \(head.seq), but no file record names process \(pid)."))
            }
            if let found = seen[head.seq] {
                if found.hash == head.hash {
                    verification.headsMatched += 1
                } else {
                    problems.append(
                        AuditProblem(
                            file: found.position.file, line: found.position.line, seq: head.seq, kind: .headMismatch,
                            detail: "Record \(head.seq) differs from the head \(source) logged."))
                }
            } else if pruned.contains(where: { $0.contains(head.seq) }) {
                if case .systemLog(let date, _) = head.source, now.timeIntervalSince(date) < spared {
                    problems.append(
                        AuditProblem(
                            file: head.file, line: nil, seq: head.seq, kind: .prunedTooEarly,
                            detail:
                                "\(source) logged record \(head.seq) less than 14 days ago, but the trail says retention removed it."
                        ))
                } else {
                    verification.headsPruned += 1
                }
            } else if let last, head.seq > last.seq {
                problems.append(
                    AuditProblem(
                        file: last.position.file, line: last.position.line + 1, seq: last.seq + 1, kind: .missing,
                        detail:
                            "\(Self.records((last.seq + 1)...head.seq)) missing after line \(last.position.line); \(source) logged record \(head.seq)."
                    ))
            } else {
                problems.append(
                    AuditProblem(
                        file: head.file, line: nil, seq: head.seq, kind: .missing,
                        detail: "Record \(head.seq), which \(source) logged, is not in the trail."))
            }
        }
        verification.problems = problems
        return verification
    }

    // Each line of a kept copy against the trail's line of the same seq.
    public static func compare(
        copy: [AuditFile], trail: [UInt64: Data], pruned: [ClosedRange<UInt64>], now: Date
    ) -> [AuditProblem] {
        var problems: [AuditProblem] = []
        for file in AuditFile.ordered(copy.map(\.name)).compactMap({ name in copy.first { $0.name == name } }) {
            for (index, raw) in AuditLine.lines(of: file.data).lines.enumerated() {
                guard case .success(let parsed) = AuditLine.parse(raw) else { continue }
                let record = parsed.record
                if let line = trail[record.seq] {
                    if line != raw {
                        problems.append(
                            AuditProblem(
                                file: file.name, line: index + 1, seq: record.seq, kind: .differsFromTrail,
                                detail: "Record \(record.seq) differs from the trail's."))
                    }
                } else if pruned.contains(where: { $0.contains(record.seq) }) {
                    if let date = record.date, now.timeIntervalSince(date) < spared {
                        problems.append(
                            AuditProblem(
                                file: file.name, line: index + 1, seq: record.seq, kind: .prunedTooEarly,
                                detail:
                                    "Record \(record.seq) is less than 14 days old, but the trail says retention removed it."
                            ))
                    }
                } else {
                    problems.append(
                        AuditProblem(
                            file: file.name, line: index + 1, seq: record.seq, kind: .missingFromTrail,
                            detail: "Record \(record.seq) is missing from the trail."))
                }
            }
        }
        return problems
    }

    static func records(_ range: ClosedRange<UInt64>) -> String {
        range.lowerBound == range.upperBound
            ? "Record \(range.lowerBound) is" : "Records \(range.lowerBound) to \(range.upperBound) are"
    }

    static func describe(_ source: AuditHead.Source) -> String {
        switch source {
        case .osmatesd: "osmatesd"
        case .systemLog(let date, let pid):
            "osmatesd (process \(pid)) in the system log at \(date.formatted(Date.ISO8601FormatStyle()))"
        }
    }
}
