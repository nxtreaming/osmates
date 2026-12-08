import Foundation
import OSMatesTesting
import Testing

// ADR-0103, ADR-0174, ADR-0194.
enum RemoteFuzzTargets {
    static let all: [FuzzTarget] = [TailnetHTTPFuzz.target, CloudHTTPFuzz.target]
    static let names = all.map(\.name)

    static func named(_ name: String) -> FuzzTarget {
        guard let target = all.first(where: { $0.name == name }) else { fatalError("no fuzz target named \(name)") }
        return target
    }
}

// Each target in a child of its own, at most OSMATES_FUZZ_JOBS at once; `make test` runs it after the unit tests.
@Suite struct RemoteFuzzTests {
    @Test(
        .timeLimit(.minutes(FuzzCampaign.timeLimitMinutes(of: RemoteFuzzTargets.names))),
        arguments: RemoteFuzzTargets.names)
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

    // A signed-in seed reaches osmatesd as its passkey, a view's upgrade is taken and a Continue asks the Mac, so the
    // target's checks of a session run.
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
        let continued = try #require(await TailnetHTTPFuzz.run(try seed("oauth-continue")))
        #expect(continued.clients.calls.consents.map(\.profile) == [.full] && continued.status == 200)
        let asked = try #require(await TailnetHTTPFuzz.run(try seed("oauth-request")))
        #expect(asked.status == 200)
        for label in ["oauth-request", "oauth-continue-no-session", "oauth-deny", "oauth-poll"] {
            let run = try #require(await TailnetHTTPFuzz.run(try seed(label)))
            #expect(run.clients.calls.consents.isEmpty, "\(label)")
        }
    }

    // A seed with the grant's access token opens its session; one without opens none, and the token endpoint is asked.
    @Test(.timeLimit(.minutes(1))) func cloudSeedsReachWhatTheyAimAt() async throws {
        func seed(_ label: String) throws -> [UInt8] {
            try #require(CloudHTTPFuzz.seeds.first { $0.label == label }).bytes
        }
        let session = try #require(await CloudHTTPFuzz.run(try seed("mcp-token")))
        #expect(session.opener.opened.count == 1 && session.status == 200)
        let refused = try #require(await CloudHTTPFuzz.run(try seed("mcp-no-token")))
        #expect(refused.opener.opened.isEmpty && refused.status == 401)
        let token = try #require(await CloudHTTPFuzz.run(try seed("token")))
        #expect(token.clients.calls.tokens.count == 1 && token.status == 400)
        let registered = try #require(await CloudHTTPFuzz.run(try seed("register")))
        #expect(registered.clients.calls.registrations.count == 1 && registered.status == 201)
    }

    @Test func everyCorpusHasATarget() throws {
        #expect(FuzzCorpus.suites["RemoteFuzzTests"] == RemoteFuzzTargets.names)
        #expect(try FuzzCorpus.orphans() == [])
    }
}
