import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import OSMatesTesting
import Testing

// Activity's Action, From and Time columns in the person's words, not the trail's names (design 11.2).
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
            "guest.revert",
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
