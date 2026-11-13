import Foundation
import OSMatesDomain
import Testing

// An export's lines, the chain check of a range read once, and an export read back (ADR-0196).
@Suite struct AuditExportTests {
    static let exported = Date(timeIntervalSince1970: 1_790_100_000)

    // Two files of a file record and five records each.
    var trail = AuditTrailBuilder(files: [5, 5])

    // Every line of the trail in order, as `auditRecords` pages give them.
    func check(_ trail: AuditTrailBuilder, after: AuditChainPoint? = nil, contiguous: Bool = true)
        -> (summary: AuditChainSummary, problems: [AuditProblem])
    {
        var check = AuditChainCheck(after: after, contiguous: contiguous)
        for file in trail.files {
            for (index, line) in file.lines.enumerated() {
                check.take(line.dropLast(), file: file.name, line: index + 1)
            }
        }
        return check.finish()
    }

    func changed(_ line: Data) throws -> Data {
        var line = line
        let at = try #require(line.range(of: Data("\"op\":\"info\"".utf8))).lowerBound + 7
        line[at] = UInt8(ascii: "x")
        return line
    }

    // An export of the trail as the exporter writes it; a filtered one's end has the check of the whole range.
    func export(_ trail: AuditTrailBuilder, machine: String? = nil, range: AuditTrailBuilder? = nil) throws -> Data {
        let (summary, _) = check(range ?? trail)
        var data = try AuditExport.line(
            AuditExportHeader(
                exported: Self.exported, since: nil, until: Self.exported, machine: machine, version: "0.9.0"))
        let lines = trail.files.flatMap(\.lines)
        data += lines.reduce(Data(), +)
        data += try AuditExport.line(AuditExportEnd(records: lines.count, chain: summary))
        return data
    }

    @Test func checksAnIntactRangeAcrossFiles() throws {
        let (summary, problems) = check(trail)
        #expect(problems.isEmpty, "\(problems)")
        #expect(summary.checked == 12 && summary.first == 1 && summary.last == 12)
        #expect(summary.prev == AuditLine.genesis && summary.hash == trail.hash && summary.problems == 0)
        #expect(summary.end == AuditChainPoint(seq: 12, hash: trail.hash))
    }

    @Test func namesTheFirstBadRecordOfABrokenChain() throws {
        var trail = trail
        trail.replace(3, of: 1, with: try changed(trail.line(3, of: 1)) + Data("\n".utf8))
        trail.remove(5, of: 1)
        let (summary, problems) = check(trail)
        #expect(problems.map(\.kind) == [.changed, .missing], "\(problems)")
        #expect(summary.problems == 2)
        #expect(summary.problem?.file == trail.files[1].name && summary.problem?.line == 3)
        #expect(summary.problem?.seq == 9)
    }

    @Test func namesARewrittenRecordOnItsOwnLine() throws {
        var trail = trail
        var record = try trail.record(at: 2).record
        record.op = "deleteMachine"
        trail.replace(2, with: try AuditLine.encode(record).line)
        let (summary, _) = check(trail)
        #expect(summary.problem?.kind == .rewritten && summary.problem?.line == 2 && summary.problem?.seq == 2)
    }

    @Test func aLineThatIsNoRecordIsAChange() {
        var trail = trail
        trail.replace(4, with: Data("not a record\n".utf8))
        let (summary, problems) = check(trail)
        #expect(problems.first?.kind == .changed && problems.first?.line == 4)
        #expect(summary.checked == 12)
    }

    @Test func goesOnFromTheExportBefore() throws {
        let before = AuditChainPoint(seq: 0, hash: AuditLine.genesis)
        #expect(check(trail, after: before).problems.isEmpty)
        let wrong = AuditChainPoint(seq: 0, hash: String(repeating: "f", count: 64))
        #expect(check(trail, after: wrong).summary.problem?.kind == .notInChain)
        var later = trail
        later.removeFile(0)
        let gap = check(later, after: before)
        #expect(gap.summary.problem?.kind == .missing && gap.summary.problem?.seq == 1, "\(gap.problems)")
        #expect(check(trail, after: AuditChainPoint(seq: 4, hash: trail.hash)).summary.problem?.kind == .moved)
    }

    @Test func aHoleRetentionNamedIsNoProblem() throws {
        var trail = AuditTrailBuilder(files: [3])
        let removed = trail.files[0].name
        trail.file()
        trail.append(type: .prune, op: "prune", detail: ["file": AuditValue(removed), "first": 1, "last": 4])
        trail.record()
        trail.removeFile(0)
        let (summary, problems) = check(trail, after: AuditChainPoint(seq: 0, hash: AuditLine.genesis))
        #expect(problems.isEmpty, "\(problems)")
        #expect(summary.pruned == [AuditSeqRange(first: 1, last: 4)])
        #expect(summary.first == 5)
    }

    @Test func aFilteredRunChecksEachLineAndTheLinksThatFollow() throws {
        var trail = trail
        trail.remove(3)
        trail.remove(4, of: 1)
        let filtered = check(trail, contiguous: false)
        #expect(filtered.problems.isEmpty, "\(filtered.problems)")
        trail.replace(2, with: try changed(trail.line(2)) + Data("\n".utf8))
        #expect(check(trail, contiguous: false).summary.problem?.kind == .changed)
    }

    @Test func keepsItsMemoryBoundedPastManyProblems() {
        var check = AuditChainCheck()
        for line in 1...(AuditChainCheck.maximumProblems + 10) {
            check.take(Data("x".utf8), file: "f", line: line)
        }
        let (summary, problems) = check.finish()
        #expect(problems.count == AuditChainCheck.maximumProblems)
        #expect(summary.problems == AuditChainCheck.maximumProblems + 10 && summary.problem?.line == 1)
    }

    @Test func namesItsFilesInTheirTimesOrder() {
        let name = AuditExport.name(at: Self.exported)
        #expect(name == "osmates-audit-2026-09-22T18-00-00Z.jsonl")
        #expect(AuditExport.isExport(name) && AuditExport.isExport("osmates-audit-2026-09-22T18-00-00Z-2.jsonl"))
        #expect(!AuditExport.isExport("000000000001-2026-09-22T18-00-00Z.jsonl"))
        #expect(!AuditExport.isExport("osmates-audit-.jsonl") && !AuditExport.isExport("notes.txt"))
        #expect(AuditExport.isPartial(AuditExport.partialName(of: name)) && !AuditExport.isExport(".\(name).partial"))
        let second = "osmates-audit-2026-09-22T18-00-00Z-2.jsonl"
        let tenth = "osmates-audit-2026-09-22T18-00-00Z-10.jsonl"
        let later = "osmates-audit-2026-09-22T18-00-01Z.jsonl"
        #expect(AuditExport.ordered([later, tenth, second, name]) == [name, second, tenth, later])
        #expect(AuditExport.schema(forVersion: "0.9.0") == "https://osmates.com/schemas/0/files/audit-export.json")
        #expect(AuditExport.schema(forVersion: "1.2.3-beta.1").contains("/schemas/1/"))
    }

    @Test func writesItsHeaderAndEndAsOneLineEach() throws {
        let header = AuditExportHeader(
            exported: Self.exported, since: Self.exported.addingTimeInterval(-60), until: Self.exported,
            after: 41, machine: "dev\u{2028}", client: "Claude Code", version: "0.9.0")
        let line = try AuditExport.line(header)
        #expect(line.last == 0x0A && line.dropLast().firstIndex(of: 0x0A) == nil)
        #expect(String(decoding: line, as: UTF8.self).contains("\\u2028"))
        let decoded = try JSONDecoder().decode(AuditExportHeader.self, from: line)
        #expect(decoded == header && decoded.type == .export && decoded.isFiltered)
        #expect(decoded.since == "2026-09-22T17:59:00.000Z")
        guard
            case .end(let end) = try JSONDecoder().decode(
                AuditExportLine.self, from: AuditExport.line(AuditExportEnd(records: 3, chain: AuditChainSummary())))
        else {
            Issue.record("An end line reads as another line.")
            return
        }
        #expect(end.records == 3)
        guard case .record(let record) = try JSONDecoder().decode(AuditExportLine.self, from: trail.line(2)) else {
            Issue.record("A trail's line reads as another line.")
            return
        }
        #expect(record.record.seq == 2)
    }

    // MARK: - Reading an export back

    @Test func readsAnExportItWrote() throws {
        let reading = AuditExportReading.read(try export(trail), name: "e.jsonl")
        #expect(reading.problems.isEmpty, "\(reading.problems)")
        #expect(reading.header?.version == "0.9.0" && reading.end?.records == 12 && reading.records == 12)
        #expect(reading.chain.first == 1 && reading.chain.last == 12 && reading.chain.hash == trail.hash)
    }

    @Test func namesAnExportCutShortOrChanged() throws {
        let data = try export(trail)
        let lines = AuditLine.lines(of: data).lines
        let cut = AuditExportReading.read(data.prefix(data.count - 40), name: "e.jsonl")
        #expect(cut.end == nil && cut.problems.contains { $0.kind == .incomplete && $0.line == lines.count })
        var changed = lines
        changed[3] = try self.changed(changed[3])
        let read = AuditExportReading.read(changed.map { $0 + Data("\n".utf8) }.reduce(Data(), +), name: "e.jsonl")
        #expect(read.problems.map(\.kind).contains(.changed))
        #expect(read.problems.first { $0.kind == .changed }?.line == 4)
        let dropped = AuditExportReading.read(
            lines.enumerated().filter { $0.offset != 5 }.map { $0.element + Data("\n".utf8) }.reduce(Data(), +),
            name: "e.jsonl")
        #expect(dropped.problems.contains { $0.kind == .missing })
        #expect(dropped.problems.contains { $0.description.contains("counts 12 records") })
    }

    @Test func namesWhatTheCheckFoundWhenItWasExported() throws {
        var broken = trail
        broken.replace(3, with: try changed(broken.line(3)) + Data("\n".utf8))
        let reading = AuditExportReading.read(try export(broken), name: "e.jsonl")
        #expect(reading.end?.chain.problems == 1)
        #expect(reading.problems.filter { $0.kind == .changed }.count == 2, "\(reading.problems)")
        #expect(reading.problems.contains { $0.detail.hasPrefix("When it was exported") })
    }

    @Test func aFileWithoutAHeaderIsNoExport() {
        let reading = AuditExportReading.read(trail.auditFiles[0].data, name: "x.jsonl")
        #expect(reading.header == nil && reading.problems.first?.kind == .notInChain)
    }

    @Test func aFilteredExportChecksNoHoles() throws {
        var filtered = trail
        filtered.remove(2)
        let reading = AuditExportReading.read(try export(filtered, machine: "dev", range: trail), name: "e.jsonl")
        #expect(reading.problems.isEmpty, "\(reading.problems)")
    }

    // MARK: - Filters

    @Test func keepsAMachinesRecordsByItsNamesAndIdentifiers() {
        let id = VirtualMachineID()
        var filter = AuditExportFilter(machine: "dev", client: nil, machines: [id: ["dev", "old-dev"]])
        let byName = AuditRecord(seq: 1, time: "", type: .call, machine: AuditMachine(name: "old-dev"), prev: "")
        let byID = AuditRecord(seq: 2, time: "", type: .call, machine: AuditMachine(id: id), prev: "")
        let result = AuditRecord(seq: 3, time: "", type: .result, ref: 2, prev: "")
        let other = AuditRecord(seq: 4, time: "", type: .call, machine: AuditMachine(name: "web"), prev: "")
        let otherResult = AuditRecord(seq: 5, time: "", type: .result, ref: 4, prev: "")
        let taken = [byName, byID, result, other, otherResult].map { filter.takes($0) }
        #expect(taken == [true, true, true, false, false])
        var byIdentifier = AuditExportFilter(machine: id.description, client: nil, machines: [id: ["dev"]])
        let (name, identifier) = (byIdentifier.takes(byName), byIdentifier.takes(byID))
        #expect(!name && identifier)
    }

    @Test func keepsAClientsRecordsWhateverItsCase() {
        var filter = AuditExportFilter(machine: nil, client: "claude code", machines: [:])
        let agent = AuditActor(kind: .agent, session: "500@1", client: "Claude Code", clientKind: "team")
        let call = AuditRecord(seq: 1, time: "", type: .call, by: agent, prev: "")
        let result = AuditRecord(seq: 2, time: "", type: .result, ref: 1, prev: "")
        let person = AuditRecord(seq: 3, time: "", type: .call, by: AuditActor(kind: .app), prev: "")
        let taken = [call, result, person].map { filter.takes($0) }
        #expect(taken == [true, true, false])
        var both = AuditExportFilter(machine: "dev", client: "Claude Code", machines: [:])
        let elsewhere = AuditRecord(
            seq: 4, time: "", type: .call, by: agent, machine: AuditMachine(name: "web"), prev: "")
        let tookElsewhere = both.takes(elsewhere)
        #expect(!tookElsewhere)
        var none = AuditExportFilter(machine: nil, client: nil, machines: [:])
        let tookPerson = none.takes(person)
        #expect(none.isEmpty && tookPerson)
    }
}

// The daily export's settings, the organization's keys and when the next one is due (ADR-0196).
@Suite struct AuditExportScheduleTests {
    static let now = Date(timeIntervalSince1970: 1_790_100_000)
    static let day: TimeInterval = 24 * 60 * 60

    @Test func takesAbsoluteFoldersAndTheHomeFolder() {
        #expect(AuditExportSetting.folder("~/Audit/", home: "/Users/dat") == "/Users/dat/Audit")
        #expect(AuditExportSetting.folder("/Volumes/Share/./audit", home: "/Users/dat") == "/Volumes/Share/audit")
        #expect(AuditExportSetting.folder("Audit", home: "/Users/dat") == nil)
        #expect(AuditExportSetting.folder("/Users/dat/../root", home: "/Users/dat") == nil)
        #expect(AuditExportSetting.folder("~other/x", home: "/Users/dat") == nil)
    }

    @Test func theOrganizationsKeysWinEachOnItsOwn() {
        let person = AuditExportSetting(folder: "/Users/dat/Audit", keep: 7)
        #expect(AuditExportSetting.effective(person: person, managed: ManagedAuditExport()) == person)
        #expect(
            AuditExportSetting.effective(person: person, managed: ManagedAuditExport(keep: 90))
                == AuditExportSetting(folder: "/Users/dat/Audit", keep: 90))
        #expect(
            AuditExportSetting.effective(person: nil, managed: ManagedAuditExport(folder: "/Library/Audit"))
                == AuditExportSetting(folder: "/Library/Audit", keep: AuditExportSetting.defaultKeep))
        #expect(AuditExportSetting.effective(person: nil, managed: ManagedAuditExport(keep: 3)) == nil)
        #expect(ManagedAuditExport(folder: "/a", keep: 3).keys == [.auditExportFolder, .auditExportKeep])
    }

    @Test func readsTheKeysFromAProfilesValues() {
        let policy = ManagedPolicy(values: [
            "AuditExportFolder": .string("~/Library/Audit"), "AuditExportKeep": .integer(14),
        ])
        #expect(policy.problems.isEmpty, "\(policy.problems)")
        let managed = ManagedAuditExport(policy, home: "/Users/dat")
        #expect(managed == ManagedAuditExport(folder: "/Users/dat/Library/Audit", keep: 14))
        #expect(policy.managedKeys == [.auditExportFolder, .auditExportKeep])
        #expect(policy.entries.map(\.folder) == ["~/Library/Audit", nil] && policy.entries.last?.count == 14)
        #expect(policy.summary == nil)
        let wrong = ManagedPolicy(values: ["AuditExportFolder": .string("Audit"), "AuditExportKeep": .boolean(true)])
        #expect(wrong.auditExportFolder == nil && wrong.auditExportKeep == nil)
        #expect(wrong.problems.map(\.key) == [.auditExportFolder, .auditExportKeep])
        #expect(ManagedPolicy(values: ["AuditExportKeep": .integer(0)]).auditExportKeep == nil)
        #expect(ManagedValue(propertyList: NSNumber(value: 30)) == .integer(30))
        #expect(ManagedValue(propertyList: NSNumber(value: 2.5)) == .other("number"))
        #expect(ManagedValue(propertyList: NSNumber(value: true)) == .boolean(true))
        #expect(ManagedRefusal(.auditExportFolder).description.contains("(managed key AuditExportFolder)"))
    }

    @Test func runsADayAfterTheLastAndAnHourAfterAFailure() {
        let none = AuditExportProgress()
        #expect(none.due(now: Self.now, every: Self.day, retry: 3600) == Self.now)
        let done = AuditExportProgress(
            last: AuditExportRun(time: Self.now, outcome: .exported, folder: "/a"), folder: "/a",
            exported: AuditChainPoint(seq: 9, hash: AuditLine.genesis))
        #expect(done.due(now: Self.now, every: Self.day, retry: 3600) == Self.now.addingTimeInterval(Self.day))
        let failed = AuditExportProgress(last: AuditExportRun(time: Self.now, outcome: .failed, folder: "/a"))
        #expect(failed.due(now: Self.now, every: Self.day, retry: 3600) == Self.now.addingTimeInterval(3600))
        // A clock set back past the last run runs it again at once.
        #expect(done.due(now: Self.now.addingTimeInterval(-60), every: Self.day, retry: 3600) < Self.now)
        #expect(done.start(in: "/a") == AuditChainPoint(seq: 9, hash: AuditLine.genesis))
        #expect(done.start(in: "/b") == nil)
    }

    @Test func recordsAnExportByItsFileAndChain() {
        let run = AuditExportRun(
            time: Self.now, outcome: .exported, folder: "/a", file: "osmates-audit-x.jsonl", records: 3,
            chain: AuditChainSummary(
                checked: 3, first: 4, last: 6, hash: AuditLine.genesis, problems: 1,
                problem: AuditProblem(file: "f", line: 2, kind: .changed, detail: "The line was changed.")),
            removed: ["osmates-audit-old.jsonl"])
        let detail = AuditDetail.export(run)
        #expect(detail["records"] == 3 && detail["first"] == 4 && detail["last"] == 6 && detail["problems"] == 1)
        #expect(detail["problem"] == AuditValue("f line 2: The line was changed."))
        #expect(detail["removed"] == .array([AuditValue("osmates-audit-old.jsonl")]))
    }
}
