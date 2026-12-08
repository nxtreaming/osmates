import Foundation
import OSMatesContracts
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// What the app reads of a link any app may open (ADR-0103).
enum PresentationFuzzTargets {
    static let all: [FuzzTarget] = [AppLinksFuzz.target]
    static let names = all.map(\.name)

    static func named(_ name: String) -> FuzzTarget {
        guard let target = all.first(where: { $0.name == name }) else { fatalError("no fuzz target named \(name)") }
        return target
    }
}

// Each target in a child of its own, at most OSMATES_FUZZ_JOBS at once; `make test` runs it after the unit tests.
@Suite struct PresentationFuzzTests {
    @Test(
        .timeLimit(.minutes(FuzzCampaign.timeLimitMinutes(of: PresentationFuzzTargets.names))),
        arguments: PresentationFuzzTargets.names)
    func survives(_ name: String) async throws {
        guard let campaign = try FuzzCampaign.make(for: PresentationFuzzTargets.named(name)) else { return }
        let survived = await FuzzCampaign.slots.run {
            await #expect(processExitsWith: .success) { [campaign = campaign as FuzzCampaign] in
                FuzzRunner.run(PresentationFuzzTargets.named(campaign.target), campaign)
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
        guard let (name, file) = FuzzCampaign.replay, PresentationFuzzTargets.names.contains(name) else { return }
        try FuzzRunner.replay(PresentationFuzzTargets.named(name), file: file)
    }

    @Test(.enabled(if: FuzzCampaign.writesSeeds)) func writesSeeds() throws {
        for target in PresentationFuzzTargets.all {
            try FuzzCorpus.write(target.seeds, of: target.name)
        }
    }

    @Test func everyTargetHasACorpus() throws {
        for name in PresentationFuzzTargets.names {
            #expect(try !FuzzCorpus.inputs(of: name).isEmpty, "\(name)")
        }
    }

    @Test func everyCorpusHasATarget() throws {
        #expect(FuzzCorpus.suites["PresentationFuzzTests"] == PresentationFuzzTargets.names)
        #expect(try FuzzCorpus.orphans() == [])
    }
}

// At most one handler takes an osmates:// link, and only the link it would make itself (ADR-0164).
enum AppLinksFuzz {
    static let machine = VirtualMachineID(UUID(uuid: (0x6F, 0x1C, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1)))

    static let target = FuzzTarget(
        name: "app-links", maximumSize: 1024,
        tokens: [
            "osmates://", "OSMATES://", "approval/", "apr-", "update", "machine/", "/snapshots", "/settings",
            "/activity", "/recordings", "/agent", "?pane=", "#", "@", ":80", "%2F", "%00", machine.description, "mac/",
            "mac-0123456789ab", "/approval/", "?", "&", "=", "~", ".", "%7E", "+", "cloud-client/", "cns-",
            "cns-0123456789ab", "account", "/sign-in", "sign-in", "%2D",
        ].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        guard let url = URL(string: String(decoding: bytes, as: UTF8.self)) else { return }
        let approval = ApprovalID(url: url)
        let remote = RemoteApprovalLink(url: url)
        let consent = CloudConsentID(url: url)
        let update = UpdateModel.isLink(url)
        let account = AccountLink(url)
        let link = AppLink(url)
        guard
            [approval != nil, remote != nil, consent != nil, update, account != nil, link != nil].count(
                where: \.self) <= 1
        else {
            fatalError("app-links: more than one reader takes \(url.absoluteString)")
        }
        if let approval {
            let digits = approval.rawValue.utf8.dropFirst(4)
            guard approval.rawValue.hasPrefix("apr-"), digits.count == 12,
                digits.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) })
            else { fatalError("app-links: a question's id that is not apr- and 12 hex digits") }
            guard ApprovalID(url: approval.url) == approval else { fatalError("app-links: a question's link changed") }
        }
        if let remote, RemoteApprovalLink(url: remote.url) != remote {
            fatalError("app-links: a paired Mac's question's link that reads back otherwise")
        }
        if let consent {
            let digits = consent.rawValue.utf8.dropFirst(4)
            guard consent.rawValue.hasPrefix("cns-"), digits.count == 12,
                digits.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) })
            else { fatalError("app-links: a cloud client's id that is not cns- and 12 hex digits") }
            guard CloudConsentID(url: consent.url) == consent else {
                fatalError("app-links: a cloud client's approval link that reads back otherwise")
            }
        }
        if let account {
            // Exact: the one spelling it makes, but for the scheme's case.
            var taken = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let scheme = taken?.scheme?.lowercased()
            taken?.scheme = scheme
            guard AccountLink(account.url) == account, taken?.url?.absoluteString == account.url.absoluteString else {
                fatalError("app-links: an account's link that reads back otherwise")
            }
        }
        if let link, AppLink(link.url) != link {
            fatalError("app-links: a machine's link that reads back otherwise")
        }
        guard UpdateModel.isLink(UpdateModel.link) else { fatalError("app-links: the update's own link is refused") }
    }

    static var seeds: [FuzzSeed] {
        let links: [(String, String)] = [
            ("snapshots", AppLink(machine: machine, destination: .snapshots).url.absoluteString),
            ("settings", AppLink(machine: machine, destination: .settings(pane: nil)).url.absoluteString),
            ("settings-pane", AppLink(machine: machine, destination: .settings(pane: .network)).url.absoluteString),
            ("activity", AppLink(machine: machine, destination: .activity).url.absoluteString),
            ("recordings", AppLink(machine: machine, destination: .recordings).url.absoluteString),
            ("approval", "osmates://approval/apr-0123456789ab"),
            ("remote-approval", "osmates://mac/mac-0123456789ab/approval/apr-0123456789ab"),
            ("cloud-consent", "osmates://cloud-client/cns-0123456789ab"),
            ("cloud-consent-uppercase", "osmates://cloud-client/cns-0123456789AB"),
            ("cloud-consent-trailing", "osmates://cloud-client/cns-0123456789ab/"),
            ("update", UpdateModel.link.absoluteString),
            ("account", AccountLink.settings.url.absoluteString),
            ("account-sign-in", AccountLink.signIn.url.absoluteString),
            ("account-sign-in-uppercase-scheme", "OSMATES://account/sign-in"),
            ("account-sign-in-uppercase-host", "osmates://ACCOUNT/sign-in"),
            ("account-sign-in-escaped", "osmates://account/sign%2Din"),
            ("account-sign-in-trailing", "osmates://account/sign-in/"),
            ("account-sign-in-query", "osmates://account/sign-in?flow=0123"),
            ("account-sign-in-fragment", "osmates://account/sign-in#x"),
            ("account-sign-in-port", "osmates://account:80/sign-in"),
            ("account-slash", "osmates://account/"),
            ("account-empty-query", "osmates://account?"),
            ("uppercase-scheme", "OSMATES://machine/\(machine)/snapshots"),
            ("port", "osmates://machine:80/\(machine)/activity"),
        ]
        return links.map { FuzzSeed($0.0, Array($0.1.utf8)) }
    }
}
