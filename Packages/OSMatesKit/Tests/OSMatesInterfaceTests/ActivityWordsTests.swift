import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import OSMatesTesting
import Testing

// Activity's Action, From and Time columns in the person's words, not the trail's names.
@Suite struct ActivityWordsTests {
    // docs/reference/mcp.json lists every tool osmates serves (ADR-0130).
    @Test func everyToolHasItsActionWords() throws {
        let tools = try ReferenceVocabulary(repository: ReferenceVocabulary.repository(of: #filePath)).tools
        #expect(tools.count >= 41)
        for tool in tools {
            let words = try #require(AuditActionWords.tool(tool), "\(tool)")
            #expect(!words.contains("_") && words != tool, "\(tool): \(words)")
        }
    }

    // A request that starts a job is recorded by the job's kind.
    @Test func everyJobKindHasItsActionWords() {
        for kind in JobKind.allCases {
            #expect(AuditActionWords.operation(kind.rawValue) != nil, "\(kind)")
        }
    }

    @Test func requestsAndEventsHaveWordsAndANewNameShowsAsTheTrailHasIt() {
        let named = [
            "startMachine", "changeSetting", "createSnapshot", "revertSnapshot", "acquireControl", "grant", "revoke",
            "readFile", "startProcess", "created", "deleted", "controlStarted", "recordingOpened", "egressBlocked",
            "guest.revert", "returnPathChanged", "returnPathsLeftOut", "returnPathsUnwatched", "addCIRunner",
            "removeCIRunner", "setImageRepositories",
        ]
        for op in named {
            #expect(AuditActionWords.operation(op) != nil, "\(op)")
        }
        #expect(ActivityWords.operation("startMachine") == "Start")
        #expect(ActivityWords.operation("somethingNewer") == "somethingNewer")
    }

    // The login job asks osmatesd to start the machines set to, which changes no setting (ADR-0123).
    @Test func startAtLoginStartsTheMachinesSetTo() {
        #expect(ActivityWords.operation("startAtLogin") == "Start the machines set to start at login")
    }

    // The name its signature gives, with who signed it; never quoted, never the id alone of a signed client.
    @Test func fromNamesTheClientAsItsSignatureDoes() {
        let agent = AuditActor(
            kind: .agent, session: "41207@1", client: "claude-code", clientKind: "team", organization: "Anthropic PBC")
        #expect(ActivityWords.from(agent) == "claude-code by Anthropic PBC")
        let command = AuditActor(kind: .cli, session: "1@1", client: "codex", clientKind: "ad-hoc")
        #expect(ActivityWords.from(command) == "codex (unverified), on the command line")
        #expect(ActivityWords.from(AuditActor(kind: .cli)) == "You, on the command line")
        #expect(ActivityWords.from(AuditActor(kind: .app)) == "You, in OSMates")
        #expect(ActivityWords.from(AuditActor(kind: .app, session: "shortcuts")) == "You, through Shortcuts")
        let guest = AuditActor(kind: .guest, client: "setup.sh")
        #expect(ActivityWords.from(guest) == "A program in the machine, as “setup.sh”", "the guest's word stays quoted")
        #expect(!ActivityWords.from(agent).contains("“"))
    }

    @Test func todayShowsTheTimeAloneAndAnEarlierDayItsDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let today = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: 6, hour: 14)))
        let morning = today.addingTimeInterval(-4 * 3600)
        let yesterday = today.addingTimeInterval(-24 * 3600)
        let lastWeek = today.addingTimeInterval(-6 * 24 * 3600)
        let time = morning.formatted(date: .omitted, time: .standard)
        #expect(ActivityWords.time(morning, today: today, calendar: calendar) == time)
        #expect(ActivityWords.time(yesterday, today: today, calendar: calendar).hasPrefix("Yesterday"))
        let earlier = ActivityWords.time(lastWeek, today: today, calendar: calendar)
        #expect(earlier != lastWeek.formatted(date: .omitted, time: .standard) && !earlier.contains("2026"))
        #expect(ActivityWords.time(nil, today: today) == "")
    }

    // A recording's header names the recorded machine's system and engine in the library's words, not raw values.
    @Test func aRecordingNamesItsMachinesSystemAndEngine() {
        #expect(LibraryWords.system(.windows) == "Windows")
        #expect(LibraryWords.engine(.virtualization) == "Virtualization.framework")
        #expect(LibraryWords.engine(.hypervisor) == "OSMates’ own engine")
        for engine in VirtualMachineEngineKind.allCases {
            #expect(LibraryWords.engine(engine) != engine.rawValue)
        }
    }
}

// Verify Trail…'s summary in the person's words; the problems themselves are osmatesd's.
@Suite struct VerifyTrailWordsTests {
    // As osmatesd sends it.
    static func verification(first: UInt64?, last: UInt64?, from: String? = nil, to: String? = nil) throws
        -> AuditVerification
    {
        let records = first.map { "\"first\": \($0), \"last\": \(last ?? $0)," } ?? ""
        let span = from.map { "\"from\": \"\($0)\", \"to\": \"\(to ?? $0)\"," } ?? ""
        let json = """
            {\(records) \(span) "files": 3, "problems": [], "notes": [],
            "headsChecked": 4, "headsMatched": 3, "headsPruned": 0,
            "prunes": [{"file": "2026-08-01.jsonl", "first": 1, "last": 1200, "time": "2026-11-01", "reason": "age"}],
            "gaps": [{"count": 2, "from": "10:00", "to": "10:01", "reason": "the disk was full"}]}
            """
        return try JSONDecoder().decode(AuditVerification.self, from: Data(json.utf8))
    }

    @Test func summarizesWhatWasChecked() throws {
        let checked = try Self.verification(first: 1201, last: 15000)
        #expect(ActivityWords.checkedRecords(checked) == "1201 to 15000")
        #expect(ActivityWords.checkedRecords(try Self.verification(first: nil, last: nil)) == "None")
        #expect(ActivityWords.matchedHeads(checked) == "3 of 4")
        #expect(ActivityWords.checkedSpan(checked) == nil)
        let from = "2026-11-01T10:00:00.000Z"
        let to = "2026-11-10T12:30:15.250Z"
        let spanned = try Self.verification(first: 1201, last: 15000, from: from, to: to)
        let time = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let interval = try time.parse(from)..<time.parse(to)
        #expect(
            ActivityWords.checkedSpan(spanned)
                == interval.formatted(.interval.year().month(.abbreviated).day().hour().minute().second()))
        #expect(
            ActivityWords.checkedSpan(try Self.verification(first: 1, last: 1, from: "yesterday", to: "today"))
                == "yesterday to today", "a time that does not parse shows as the trail wrote it")
        #expect(
            ActivityWords.problemsFound(1) == "1 Problem Found" && ActivityWords.problemsFound(2) == "2 Problems Found")
        #expect(
            ActivityWords.gap(checked.gaps[0])
                == "2 records could not be written from 10:00 to 10:01: the disk was full")
        #expect(ActivityWords.prune(checked.prunes[0]) == "Records 1 to 1200 of 2026-08-01.jsonl, removed 2026-11-01")
    }
}
