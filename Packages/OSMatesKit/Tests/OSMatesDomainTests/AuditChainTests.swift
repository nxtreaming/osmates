import Foundation
import OSMatesDomain
import Testing

// A change or a deletion is named by its file and line, across files, against heads and against a kept copy
// (ADR-0098 point 11).
@Suite struct AuditChainTests {
    static let now = Date(timeIntervalSince1970: 1_790_100_000)

    // Three files of a file record and six records each.
    var trail = AuditTrailBuilder(files: [6, 6, 6])

    func verify(_ trail: AuditTrailBuilder, heads: [AuditHead] = []) -> AuditVerification {
        AuditChain.verify(trail.auditFiles, heads: heads, now: Self.now)
    }

    func problems(_ trail: AuditTrailBuilder, heads: [AuditHead] = []) -> [AuditProblem] {
        verify(trail, heads: heads).problems
    }

    func changed(_ line: Data, at index: Int) -> Data {
        var line = line
        line[line.startIndex + index] = line[line.startIndex + index] == UInt8(ascii: "a") ? 0x62 : 0x61
        return line
    }

    @Test func acceptsAnIntactTrailAcrossFiles() {
        let verification = verify(trail, heads: [trail.head()])
        #expect(verification.problems.isEmpty, "\(verification.problems)")
        #expect(verification.files == 3)
        #expect(verification.first == 1 && verification.last == 21)
        #expect(verification.headsChecked == 1 && verification.headsMatched == 1)
        #expect(verification.head?.line == 7)
    }

    @Test func namesAChangedLine() throws {
        var trail = trail
        let line = trail.line(5)
        let at = try #require(line.range(of: Data("\"op\":\"info\"".utf8))).lowerBound - line.startIndex + 7
        trail.replace(5, with: changed(line, at: at) + Data("\n".utf8))
        let found = problems(trail)
        #expect(found.count == 1, "\(found)")
        #expect(found.first?.kind == .changed && found.first?.line == 5 && found.first?.file == trail.files[0].name)
        #expect(found.first?.description.contains("\(trail.files[0].name) line 5") == true)
    }

    @Test func namesARewrittenLine() throws {
        var trail = trail
        var record = try trail.record(at: 5).record
        record.op = "deleteMachine"
        trail.replace(5, with: try AuditLine.encode(record).line)
        let found = problems(trail)
        #expect(found.map(\.kind) == [.rewritten], "\(found)")
        #expect(found.first?.line == 5 && found.first?.file == trail.files[0].name)
    }

    @Test func namesADeletedLine() {
        var trail = trail
        trail.remove(5)
        let found = problems(trail)
        #expect(found.map(\.kind) == [.missing], "\(found)")
        #expect(found.first?.line == 5 && found.first?.seq == 5)
    }

    @Test func namesTheLastLineDeletedFromAClosedFile() {
        var trail = trail
        trail.remove(7)
        let found = problems(trail)
        #expect(found.map(\.kind) == [.missing], "\(found)")
        #expect(found.first?.file == trail.files[0].name && found.first?.line == 7 && found.first?.seq == 7)
        #expect(found.first?.detail.contains(trail.files[1].name) == true)
    }

    @Test func namesTheLastLineDeletedFromTheCurrentFileAgainstAHead() {
        var trail = trail
        let head = trail.head()
        trail.remove(7, of: 2)
        #expect(problems(trail).isEmpty)
        let found = problems(trail, heads: [head])
        #expect(found.map(\.kind) == [.missing], "\(found)")
        #expect(found.first?.file == trail.files[2].name && found.first?.line == 7 && found.first?.seq == 21)
    }

    @Test func namesMovedAndRepeatedLines() {
        var moved = trail
        let third = moved.line(3)
        moved.remove(3)
        moved.replace(5, with: moved.line(5) + Data("\n".utf8) + third + Data("\n".utf8))
        let found = problems(moved)
        #expect(found.map(\.kind) == [.moved], "\(found)")
        #expect(found.first?.seq == 3 && found.first?.line == 6)

        var repeated = trail
        repeated.replace(4, with: repeated.line(4) + Data("\n".utf8) + repeated.line(4) + Data("\n".utf8))
        let again = problems(repeated)
        #expect(again.map(\.kind) == [.repeated], "\(again)")
        #expect(again.first?.seq == 4 && again.first?.line == 5)
    }

    @Test func takesAPrunedFileAsRetention() {
        var trail = trail
        trail.append(
            type: .prune, op: "prune",
            detail: [
                "file": AuditValue(trail.files[0].name), "first": 1, "last": 7, "reason": "older than 90 days",
            ])
        let first = trail.files[0]
        trail.removeFile(0)
        let verification = verify(trail, heads: [AuditHead(seq: 3, hash: "x", file: first.name)])
        #expect(verification.problems.isEmpty, "\(verification.problems)")
        #expect(verification.prunes.map(\.file) == [first.name])
        #expect(verification.headsPruned == 1)
    }

    @Test func namesAMissingFile() {
        var trail = trail
        let second = trail.files[1].name
        trail.removeFile(1)
        let found = problems(trail)
        #expect(found.contains { $0.kind == .fileMissing && $0.file == second }, "\(found)")
    }

    @Test func namesAFileOutsideTheChain() {
        var trail = trail
        trail.remove(1, of: 1)
        let found = problems(trail)
        #expect(found.contains { $0.kind == .notInChain && $0.file == trail.files[1].name && $0.line == 1 }, "\(found)")
    }

    @Test func namesAnIncompleteLastLine() {
        var trail = trail
        trail.replace(7, of: 2, with: trail.line(7, of: 2).prefix(50))
        let found = problems(trail)
        #expect(found.map(\.kind) == [.incomplete], "\(found)")
        #expect(found.first?.file == trail.files[2].name && found.first?.line == 7)

        // One the next osmatesd found at its start is a note.
        var noted = AuditTrailBuilder(files: [3])
        noted.file(found: "incomplete")
        var files = noted.auditFiles
        files[0].data += Data(#"{"by":{"kind":"cli"},"det"#.utf8)
        let verification = AuditChain.verify(files, heads: [], now: Self.now)
        #expect(verification.problems.isEmpty, "\(verification.problems)")
        #expect(verification.notes.count == 1)
    }

    @Test func ordersFilesBySeqWhenTheClockGoesBack() {
        var trail = AuditTrailBuilder()
        for (first, year) in [(1, 2026.0), (5, 2020.0), (9, 2019.0)] {
            trail.file(
                named: AuditFile.name(first: UInt64(first), at: Date(timeIntervalSince1970: (year - 1970) * 31_557_600))
            )
            for _ in 0..<3 {
                trail.record()
            }
        }
        let verification = AuditChain.verify(trail.auditFiles.reversed(), heads: [trail.head()], now: Self.now)
        #expect(verification.problems.isEmpty, "\(verification.problems)")
        #expect(verification.head?.file == trail.files[2].name)
    }

    @Test func readsSeqsOfNamesAndHeadsAsDigitsOnly() {
        let name = AuditFile.name(first: 42, at: Self.now)
        let hash = String(repeating: "a", count: 64)
        #expect(AuditFile.firstSeq(of: name) == 42)
        #expect(AuditFile.firstSeq(of: "+" + name.dropFirst()) == nil)
        #expect(AuditHead(message: "audit head 42 \(hash) \(name)", source: .osmatesd)?.seq == 42)
        for seq in ["+42", "-0"] {
            #expect(AuditHead(message: "audit head \(seq) \(hash) \(name)", source: .osmatesd) == nil, "\(seq)")
        }
    }

    @Test func comparesEveryHeadOsmatesdLogged() throws {
        let heads = [3, 9, 20].map { seq in
            AuditHead(
                seq: UInt64(seq), hash: (try? self.hash(of: UInt64(seq), in: trail)) ?? "", file: "",
                source: .systemLog(date: Self.now.addingTimeInterval(-3600), pid: 4242))
        }
        // The same trail written again from record 2 on, with consistent file records.
        var forged = AuditTrailBuilder()
        forged.date = Date(timeIntervalSince1970: 1_790_000_500)
        forged.file()
        for _ in 0..<6 { forged.record(op: "status") }
        forged.file()
        for _ in 0..<6 { forged.record(op: "status") }
        forged.file()
        for _ in 0..<6 { forged.record(op: "status") }
        let found = AuditChain.verify(forged.auditFiles, heads: heads, now: Self.now).problems
        #expect(found.filter { $0.kind == .headMismatch }.compactMap(\.seq) == [3, 9, 20], "\(found)")
    }

    func hash(of seq: UInt64, in trail: AuditTrailBuilder) throws -> String {
        for file in trail.auditFiles {
            for line in AuditLine.lines(of: file.data).lines {
                let parsed = try AuditLine.parse(line).get()
                if parsed.record.seq == seq { return parsed.hash }
            }
        }
        throw AuditLineProblem.incomplete
    }

    @Test func namesAHeadFromAnOsmatesdTheTrailDoesNotName() throws {
        let head = AuditHead(
            seq: 9, hash: try hash(of: 9, in: trail), file: trail.files[1].name,
            source: .systemLog(date: Self.now, pid: 999))
        let found = problems(trail, heads: [head])
        #expect(found.map(\.kind) == [.unnamedWriter], "\(found)")
    }

    @Test func namesARecentRecordTheTrailSaysWasPruned() throws {
        var forged = AuditTrailBuilder(files: [6, 6])
        forged.append(
            type: .prune, op: "prune",
            detail: ["file": "000000000016-2026-10-27T00-00-00Z.jsonl", "first": 16, "last": 40, "reason": "forged"])
        let head = AuditHead(
            seq: 30, hash: String(repeating: "a", count: 64), file: "000000000016-2026-10-27T00-00-00Z.jsonl",
            source: .systemLog(date: Self.now.addingTimeInterval(-2 * 86_400), pid: 4242))
        let found = AuditChain.verify(forged.auditFiles, heads: [head], now: Self.now).problems
        #expect(found.map(\.kind) == [.prunedTooEarly], "\(found)")
        let old = AuditHead(
            seq: 30, hash: head.hash, file: head.file,
            source: .systemLog(date: Self.now.addingTimeInterval(-20 * 86_400), pid: 4242))
        #expect(AuditChain.verify(forged.auditFiles, heads: [old], now: Self.now).problems.isEmpty)
    }

    @Test func checksACopysOwnChainAndItsLinesAgainstTheTrail() throws {
        var lines: [UInt64: Data] = [:]
        for file in trail.auditFiles {
            for line in AuditLine.lines(of: file.data).lines {
                lines[try AuditLine.parse(line).get().record.seq] = Data(line)
            }
        }
        var copy = trail
        copy.removeFile(0)
        let copied = copy.auditFiles
        #expect(AuditChain.verify(copied, heads: [], now: Self.now, startsAnywhere: true).problems.isEmpty)
        #expect(AuditChain.compare(copy: copied, trail: lines, pruned: [], now: Self.now).isEmpty)

        let at = try #require(copy.line(3).range(of: Data("\"info\"".utf8))).lowerBound - copy.line(3).startIndex + 2
        copy.replace(3, with: changed(copy.line(3), at: at) + Data("\n".utf8))
        let own = AuditChain.verify(copy.auditFiles, heads: [], now: Self.now, startsAnywhere: true).problems
        #expect(own.map(\.kind) == [.changed] && own.first?.line == 3, "\(own)")
        let differs = AuditChain.compare(copy: copy.auditFiles, trail: lines, pruned: [], now: Self.now)
        #expect(differs.map(\.kind) == [.differsFromTrail] && differs.first?.line == 3, "\(differs)")

        var shorter = lines
        shorter[10] = nil
        let lacking = AuditChain.compare(copy: copied, trail: shorter, pruned: [], now: Self.now)
        #expect(lacking.map(\.kind) == [.missingFromTrail] && lacking.first?.seq == 10, "\(lacking)")

        var deleted = trail
        deleted.removeFile(0)
        deleted.remove(3)
        let gone = AuditChain.verify(deleted.auditFiles, heads: [], now: Self.now, startsAnywhere: true).problems
        #expect(gone.map(\.kind) == [.missing] && gone.first?.line == 3 && gone.first?.seq == 10, "\(gone)")
    }

    @Test func namesACopysRecentRecordTheTrailSaysWasPruned() {
        func copy(daysAgo: Double) -> [AuditFile] {
            var copy = AuditTrailBuilder()
            copy.date = Self.now.addingTimeInterval(-daysAgo * 86_400)
            copy.file()
            copy.record()
            return copy.auditFiles
        }
        let recent = AuditChain.compare(copy: copy(daysAgo: 2), trail: [:], pruned: [1...2], now: Self.now)
        #expect(recent.map(\.kind) == [.prunedTooEarly, .prunedTooEarly], "\(recent)")
        #expect(AuditChain.compare(copy: copy(daysAgo: 20), trail: [:], pruned: [1...2], now: Self.now).isEmpty)
        let unpruned = AuditChain.compare(copy: copy(daysAgo: 20), trail: [:], pruned: [2...2], now: Self.now)
        #expect(unpruned.map(\.kind) == [.missingFromTrail] && unpruned.first?.seq == 1, "\(unpruned)")
    }

    // A seq is the files' to say: one no record can follow is named, never added to.
    @Test func namesTheLargestSeqWithoutOverflow() throws {
        var trail = AuditTrailBuilder(files: [3])
        let record = AuditRecord(
            seq: .max, time: AuditRecord.time(trail.date), type: .call, by: .osmatesd, op: "info", prev: trail.hash)
        trail.replace(4, with: try AuditLine.encode(record).line)
        let head = AuditHead(
            seq: .max, hash: String(repeating: "a", count: 64), file: trail.files[0].name,
            source: .systemLog(date: Self.now, pid: 4242))
        let found = problems(trail, heads: [head])
        #expect(found.map(\.kind) == [.missing, .headMismatch], "\(found)")
        #expect(found.first?.detail.contains("Records 4 to 18446744073709551614") == true, "\(found)")

        let short = AuditTrailBuilder(files: [3])
        let far = AuditHead(
            seq: .max, hash: String(repeating: "a", count: 64), file: short.files[0].name,
            source: .systemLog(date: Self.now, pid: 4242))
        let missing = problems(short, heads: [far])
        #expect(missing.map(\.kind) == [.missing] && missing.first?.seq == 5, "\(missing)")
    }

    // A prune record of a file that is still there names no removal, as when its removal failed.
    @Test func listsNoPruneOfAFileStillThere() {
        var trail = AuditTrailBuilder(files: [3, 3])
        trail.append(
            type: .prune, op: "prune",
            detail: ["file": AuditValue(trail.files[0].name), "first": 1, "last": 4, "reason": "older than 90 days"])
        let verification = verify(trail)
        #expect(verification.prunes.isEmpty && verification.problems.isEmpty, "\(verification)")
    }
}

// A file's start from its name, which bounds reads by time (ADR-0107 point 8).
@Suite struct AuditFileStartTests {
    @Test func readsTheStartFromTheName() {
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        #expect(AuditFile.start(of: AuditFile.name(first: 42, at: date)) == date)
        #expect(AuditFile.start(of: "lock") == nil)
        #expect(AuditFile.start(of: "000000000001-garbage.jsonl") == nil)
    }
}
