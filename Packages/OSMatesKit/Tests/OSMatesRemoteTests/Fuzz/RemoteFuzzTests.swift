import Foundation
import OSMatesTesting
import Testing

// ADR-0103, ADR-0174.
enum RemoteFuzzTargets {
    static let all: [FuzzTarget] = [TailnetHTTPFuzz.target]
    static let names = all.map(\.name)

    static func named(_ name: String) -> FuzzTarget {
        guard let target = all.first(where: { $0.name == name }) else { fatalError("no fuzz target named \(name)") }
        return target
    }
}

// Each target in a child of its own, at most OSMATES_FUZZ_JOBS at once beside the other modules' targets; `make test`
// runs it after the unit tests.
@Suite struct RemoteFuzzTests {
    @Test(.timeLimit(.minutes(FuzzCampaign.timeLimitMinutes)), arguments: RemoteFuzzTargets.names)
    func survives(_ name: String) async throws {
        guard let campaign = try FuzzCampaign.make(for: RemoteFuzzTargets.named(name)) else { return }
        let survived = await FuzzCampaign.slots.run {
            await #expect(processExitsWith: .success) { [campaign = campaign as FuzzCampaign] in
                FuzzRunner.run(RemoteFuzzTargets.named(campaign.target), campaign)
            } != nil
        }
        guard survived else {
            let finding = try FuzzRunner.finding(of: campaign)
            Attachment.record(finding.input, named: "\(name)-\(finding.kind.rawValue).bin")
            Attachment.record(finding.standardError, named: "\(name)-stderr.txt")
            Issue.record(Comment(rawValue: finding.issue))
            return
        }
        if campaign.seconds != nil {
            for line in FuzzRunner.summary(of: campaign) { print(line) }
        }
        FuzzRunner.removeWork(of: campaign)
    }

    @Test(.enabled(if: FuzzCampaign.replay != nil)) func replays() throws {
        guard let (name, file) = FuzzCampaign.replay, RemoteFuzzTargets.names.contains(name) else { return }
        try FuzzRunner.replay(RemoteFuzzTargets.named(name), file: file)
    }

    @Test(.enabled(if: FuzzCampaign.writesSeeds)) func writesSeeds() throws {
        for target in RemoteFuzzTargets.all {
            try FuzzCorpus.write(target.seeds, of: target.name)
        }
    }

    @Test func everyTargetHasACorpus() throws {
        for name in RemoteFuzzTargets.names {
            #expect(try !FuzzCorpus.inputs(of: name).isEmpty, "\(name)")
        }
    }

    // A signed-in seed reaches osmatesd as its passkey, and a view's upgrade is taken, so the target's checks of a
    // session run.
    @Test(.timeLimit(.minutes(1))) func tailnetSeedsReachWhatTheyAimAt() async throws {
        func seed(_ label: String) throws -> [UInt8] {
            try #require(TailnetHTTPFuzz.seeds.first { $0.label == label }).bytes
        }
        let questions = try #require(await TailnetHTTPFuzz.run(try seed("questions")))
        #expect(questions.helper.reads == [TailnetHTTPFuzz.passkey])
        let answered = try #require(await TailnetHTTPFuzz.run(try seed("answer")))
        #expect(answered.helper.answers.map(\.0) == [TailnetHTTPFuzz.question])
        let subscribed = try #require(await TailnetHTTPFuzz.run(try seed("subscribe")))
        #expect(subscribed.helper.subscriptions.count == 1)
        let forged = try #require(await TailnetHTTPFuzz.run(try seed("machines-forged-cookie")))
        #expect(forged.helper.reads.isEmpty)
        let view = try #require(await TailnetHTTPFuzz.run(try seed("view")))
        #expect(view.admitted == TailnetHTTPFuzz.passkey)
        for label in ["view-cross-site", "view-no-session"] {
            #expect(try #require(await TailnetHTTPFuzz.run(try seed(label))).admitted == nil, "\(label)")
        }
        let controlled = try #require(await TailnetHTTPFuzz.run(try seed("control")))
        #expect(controlled.helper.controls.map(\.2) == [TailnetHTTPFuzz.passkey])
        let signedIn = try #require(await TailnetHTTPFuzz.run(try seed("machine-sign-in")))
        #expect(signedIn.helper.machineSignIns.map(\.1) == [true])
        for label in ["session-undo", "undo", "power"] {
            #expect(try #require(await TailnetHTTPFuzz.run(try seed(label))).helper.machineRequests == 1, "\(label)")
        }
        for label in ["control-no-session", "control-cross-site", "power-no-machine"] {
            #expect(try #require(await TailnetHTTPFuzz.run(try seed(label))).helper.machineRequests == 0, "\(label)")
        }
    }

    @Test func everyCorpusHasATarget() throws {
        #expect(FuzzCorpus.suites["RemoteFuzzTests"] == RemoteFuzzTargets.names)
        #expect(try FuzzCorpus.orphans() == [])
    }
}
