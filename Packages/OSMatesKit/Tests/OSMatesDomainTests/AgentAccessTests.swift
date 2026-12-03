import Foundation
import OSMatesDomain
import Testing

@Suite struct AgentProfileTests {
    @Test func readOnlyObservesAndReads() {
        let allowed = AgentOperation.Kind.allCases.filter(AgentProfile.readOnly.allows)
        #expect(Set(allowed) == [.observe, .readFiles])
        #expect(AgentProfile.readOnly.scopes == [.observe, .guestFiles])
    }

    @Test func operatorChangesButDoesNotCreate() {
        let profile = AgentProfile.operator
        for kind: AgentOperation.Kind in [
            .input, .execute, .writeFiles, .snapshot, .revert, .start, .stop, .copy, .control, .forward,
        ] {
            #expect(profile.allows(kind))
        }
        for kind: AgentOperation.Kind in [.create, .clone, .run, .delete] {
            #expect(!profile.allows(kind))
        }
    }

    @Test func fullDoesEverything() {
        #expect(AgentOperation.Kind.allCases.allSatisfy(AgentProfile.full.allows))
        // Forwards of the Mac's ports need it (ADR-0084).
        #expect(AgentProfile.full.scopes.contains(.network) && AgentProfile.operator.scopes.contains(.network))
        #expect(!AgentProfile.readOnly.scopes.contains(.network) && !AgentProfile.readOnly.allows(.forward))
    }
}

@Suite struct PermissionGrantTests {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    let owner = MachineOwner(processIdentifier: 77, startedAt: Date(timeIntervalSince1970: 1_000))
    var session: AgentSessionID { .process(owner) }
    let machine = PermissionTarget.machine(VirtualMachineID())

    func client(_ kind: AgentClient.Kind) -> AgentClient {
        AgentClient(key: "key-\(kind.rawValue)", kind: kind, name: "claude-code")
    }

    @Test func aDayGrantExpires() throws {
        let grant = try PermissionGrant.granting(
            [.observe], to: client(.team), on: machine, for: .day, session: session, at: now)

        #expect(grant.scopes(at: now.addingTimeInterval(24 * 60 * 60 - 1)) == [.observe])
        #expect(grant.scopes(at: now.addingTimeInterval(24 * 60 * 60)).isEmpty)
        #expect(grant.duration == .day)
    }

    @Test func alwaysOnlyForVerifiedClients() throws {
        let always = try PermissionGrant.granting(
            [.input], to: client(.team), on: machine, for: .always, session: session, at: now)
        #expect(always.expiresAt == nil && always.session == nil)
        for kind: AgentClient.Kind in [.adHoc, .unsigned] {
            #expect(throws: AgentAccessError.self) {
                try PermissionGrant.granting(
                    [.input], to: client(kind), on: machine, for: .always, session: session, at: now)
            }
            _ = try PermissionGrant.granting(
                [.input], to: client(kind), on: machine, for: .day, session: session, at: now)
        }
    }

    @Test func unidentifiedClientsGetOnlyTheSession() throws {
        let unidentified = AgentClient.unidentified(session: owner, reportedName: "Claude Code")
        #expect(unidentified.kind.durations == [.session])
        #expect(throws: AgentAccessError.self) {
            try PermissionGrant.granting(
                [.observe], to: unidentified, on: machine, for: .day, session: session, at: now)
        }
        let grant = try PermissionGrant.granting(
            [.observe], to: unidentified, on: machine, for: .session, session: session, at: now)
        #expect(grant.session == session)
        var book = PermissionBook()
        book.saw(unidentified, at: now)
        #expect(book.clients.isEmpty)
    }

    @Test func sessionGrantsAreNeverStored() throws {
        let kept = try PermissionGrant.granting(
            [.observe], to: client(.team), on: machine, for: .always, session: session, at: now)
        let session = try PermissionGrant.granting(
            [.input], to: client(.team), on: machine, for: .session, session: session, at: now)
        let book = PermissionBook(grants: [kept, session])

        let stored = try PermissionBook.decode(try book.encoded())

        #expect(stored.grants == [kept])
    }

    @Test func newMachinesHoldLifecycleOnly() {
        let operation = AgentOperation.makeMachine(.create)
        #expect(operation.target == .newMachines)
        #expect(operation.scopes == [.lifecycle])
        #expect(AgentOperation.hostFile("/Users/me/Downloads/win.iso", for: "installs dev").scopes.isEmpty)
    }

    @Test func expiredGrantsGiveNothing() {
        let grant = PermissionGrant(
            clientKey: "k", target: machine, scopes: [.observe], grantedAt: now, expiresAt: now.addingTimeInterval(-1))
        #expect(grant.isExpired(at: now))
        #expect(grant.scopes(at: now).isEmpty)
    }

    @Test func needsConfirmationGivesNothing() {
        let grant = PermissionGrant(clientKey: "k", target: machine, scopes: [.input], needsConfirmation: true)
        #expect(grant.scopes(at: now).isEmpty)
    }

    @Test func refusesAnotherVersionOfTheBook() throws {
        var object = try #require(
            JSONSerialization.jsonObject(with: try PermissionBook().encoded()) as? [String: Any])
        object["version"] = 2
        #expect(throws: AgentAccessError.unreadableBook("version 2")) {
            try PermissionBook.decode(try JSONSerialization.data(withJSONObject: object))
        }
    }
}

@Suite struct AgentClientTests {
    // An app bundle's name; “claude-code” by Anthropic PBC; an ad hoc file name marked unverified; the reported name is
    // never the name.
    @Test func namesComeFromTheSignature() {
        let app = AgentClient(
            signature: CodeSignature(
                executable: "/Applications/Cursor.app/Contents/MacOS/Cursor", identifier: "com.todesktop.cursor",
                teamIdentifier: "VDXQ22DGB9", designatedRequirement: "identifier com.todesktop.cursor",
                organization: "Anysphere Inc.", bundleName: "Cursor"),
            reportedName: "Claude Code")
        #expect(app.kind == .team && app.name == "Cursor" && app.key == "identifier com.todesktop.cursor")

        let claude = AgentClient(
            signature: CodeSignature(
                executable: "/Users/me/.local/share/claude/versions/2.1.296", identifier: "com.anthropic.claude-code",
                teamIdentifier: "Q6L2SF6YDW", designatedRequirement: "identifier \"com.anthropic.claude-code\"",
                organization: "Anthropic PBC", signer: "Developer ID Application: Anthropic PBC (Q6L2SF6YDW)"),
            reportedName: "Claude Code")
        #expect(claude.displayName == "“claude-code” by Anthropic PBC")
        #expect(claude.reportedLine == "Reports itself as \"Claude Code\".")

        let runner = AgentClient(
            signature: CodeSignature(
                executable: "/Applications/Xcode.app/Contents/Developer/usr/bin/swiftpm-testing-helper",
                identifier: "swiftpm-testing-helper", isAdHoc: true, codeDirectoryHash: "abc123"),
            reportedName: "Codex")
        #expect(runner.kind == .adHoc && runner.key == "cdhash:abc123")
        #expect(runner.displayName == "“swiftpm-testing-helper” (unverified)")

        let unsigned = AgentClient(signature: CodeSignature(executable: "/usr/local/bin/agent", isSigned: false))
        #expect(unsigned.kind == .unsigned && unsigned.key == "path:/usr/local/bin/agent")
        #expect(!unsigned.displayName.contains("Claude"))
    }

    @Test func aReportedNameIsEscaped() {
        let client = AgentClient(key: "k", kind: .team, name: "x", reportedName: "Claude\u{202E}edoC")
        #expect(client.reportedLine?.contains("\u{202E}") == false)
    }
}

@Suite struct ApprovalTests {
    @Test func idFormat() {
        let id = ApprovalID()
        #expect(id.description.hasPrefix("apr-") && id.description.count == 16)
        #expect(ApprovalID(id.description) == id)
        #expect(ApprovalID("apr-0123456789AB") == nil)
        #expect(ApprovalID("job-0123456789ab") == nil)
        #expect(ApprovalID("apr-012345678\u{FF19}ab") == nil, "a fullwidth 9")
        #expect(ApprovalID("apr-012345678\u{FF19}") == nil, "a fullwidth 9 in 16 bytes")
    }

    @Test func theURLCarriesOnlyTheID() throws {
        let id = try #require(ApprovalID("apr-0123456789ab"))
        #expect(id.url.absoluteString == "osmates://approval/apr-0123456789ab")
        #expect(ApprovalID(url: id.url) == id)
    }

    // The site's address for the same id, which macOS opens in the app that claims osmates.com's links.
    @Test func theWebLinkCarriesOnlyTheID() throws {
        let id = try #require(ApprovalID("apr-0123456789ab"))
        #expect(id.webURL.absoluteString == "https://osmates.com/approval/apr-0123456789ab")
        #expect(ApprovalID(url: id.webURL) == id)
        #expect(id.link(.web) == id.webURL && id.link(.appScheme) == id.url)
        #expect(ApprovalLinkForm(associatedDomains: ["applinks:account.tablepro.app", "applinks:osmates.com"]) == .web)
        #expect(ApprovalLinkForm(associatedDomains: ["webcredentials:osmates.com"]) == .appScheme)
        #expect(ApprovalLinkForm(associatedDomains: []) == .appScheme)
    }

    @Test func parsingRefusesAnythingElse() {
        for text in [
            "osmates://approval/apr-0123456789ab?answer=allow", "osmates://approval/apr-0123456789ab#allow",
            "osmates://approval/apr-0123456789ab/allow", "osmates://dev/info", "osmates://approval/",
            "https://approval/apr-0123456789ab", "osmates://user@approval/apr-0123456789ab",
            "osmates://approval:80/apr-0123456789ab", "http://osmates.com/approval/apr-0123456789ab",
            "https://www.osmates.com/approval/apr-0123456789ab", "https://osmates.com/apr-0123456789ab",
            "https://osmates.com/approval/apr-0123456789ab/allow", "https://osmates.com/approval/apr-0123456789ab?x=1",
            "https://osmates.com:8443/approval/apr-0123456789ab", "https://osmates.com/approval/apr-0123456789AB",
            "osmates://osmates.com/approval/apr-0123456789ab",
        ] {
            #expect(URL(string: text).flatMap(ApprovalID.init(url:)) == nil, "\(text)")
        }
    }

    @Test func expiresAfterTenMinutes() {
        let created = Date(timeIntervalSince1970: 2_000_000_000)
        let question = ApprovalRequest(
            sequence: 1, client: AgentClient(key: "k", kind: .team, name: "codex"),
            session: .process(MachineOwner(processIdentifier: 5, startedAt: created)),
            subject: .useAgain(machine: VirtualMachineID(), name: "dev"),
            createdAt: created)
        #expect(!question.hasExpired(at: created.addingTimeInterval(599)))
        #expect(question.hasExpired(at: created.addingTimeInterval(600)))
        #expect(question.durations == [.session, .day, .always])
        let deletion = ApprovalRequest(
            sequence: 2, client: question.client, session: question.session,
            subject: .deleteMachine(machine: VirtualMachineID(), name: "dev", snapshots: 2), createdAt: created)
        #expect(deletion.durations.isEmpty)
    }

    static let claude = AgentClient(
        key: "identifier \"com.anthropic.claude-code\"", kind: .team, name: "claude-code",
        executable: "/Users/me/.local/share/claude/versions/2.1.319")

    // A client nobody answers in, such as `claude -p`, is told what grant answers the question for 24 hours (ADR-0077
    // point 8): what it needs on the machine with its shares, each in its own mode, or the copies in the copy's folder.
    @Test func aQuestionSaysHowToAllowTheClientAhead() {
        let dev = VirtualMachineID()
        let key = Self.claude.key
        let exec = ApprovalSubject.grant(
            GrantQuestion(target: .machine(dev), machineName: "dev", needed: [.execAdmin, .observe], offered: []))
        #expect(
            exec.allowAhead(by: Self.claude)
                == AllowAhead(client: key, target: .machine("dev"), scopes: [.observe, .execAdmin]))
        #expect(exec.allowAhead(by: Self.claude)?.duration == .day)

        let shares = [
            SharedFolder(name: "code", folder: URL(filePath: "/Users/me/My Code"), readOnly: true),
            SharedFolder(name: "docs", folder: URL(filePath: "/Users/me/docs"), readOnly: false),
        ]
        let shared = ApprovalSubject.grant(
            GrantQuestion(
                target: .machine(dev), machineName: "dev", needed: [.input, .hostTransfer], offered: [],
                shares: shares))
        #expect(
            shared.allowAhead(by: Self.claude)?.folders == [
                FolderAllowance(path: "/Users/me/My Code", readOnly: true),
                FolderAllowance(path: "/Users/me/docs", readOnly: false),
            ])

        let create = ApprovalSubject.grant(
            GrantQuestion(target: .newMachines, machineName: nil, needed: [.lifecycle], offered: []))
        #expect(
            create.allowAhead(by: Self.claude) == AllowAhead(client: key, target: .newMachines, scopes: [.lifecycle]))

        func copy(_ direction: CopyQuestion.Direction, folder: String?) -> ApprovalSubject {
            .copy(
                CopyQuestion(
                    direction: direction, machine: dev, machineName: "dev", guestPath: "/root/a",
                    hostPath: "/Users/me/out/a", folder: folder))
        }
        #expect(
            copy(.toGuest, folder: "/Users/me/out").allowAhead(by: Self.claude)
                == AllowAhead(
                    client: key, target: .machine("dev"), scopes: [.hostTransfer],
                    folders: [FolderAllowance(path: "/Users/me/out", readOnly: true)]))
        #expect(
            copy(.toMac, folder: "/Users/me/out").allowAhead(by: Self.claude)?.folders == [
                FolderAllowance(path: "/Users/me/out", readOnly: false)
            ])
        #expect(copy(.toMac, folder: nil).allowAhead(by: Self.claude) == nil)
    }

    // What asks each time, and a client that can only be allowed for its session, have no grant.
    @Test func onlyWhatCanBeAllowedAheadSaysHow() {
        let dev = VirtualMachineID()
        let web = PortForward(hostPort: 8080, guestPort: 80)
        for subject: ApprovalSubject in [
            .hostFile(path: "/Users/me/Win11.iso", purpose: "installs Windows"),
            .deleteMachine(machine: dev, name: "dev", snapshots: 1),
            .useAgain(machine: dev, name: "dev"),
            .forward(ForwardQuestion(machine: dev, machineName: "dev", forwards: [web])),
        ] {
            #expect(subject.allowAhead(by: Self.claude) == nil, "\(subject.summary)")
        }

        let observe = ApprovalSubject.grant(
            GrantQuestion(target: .machine(dev), machineName: "dev", needed: [.observe], offered: []))
        let owner = MachineOwner(processIdentifier: 5, startedAt: .now)
        #expect(observe.allowAhead(by: .unidentified(session: owner, reportedName: "Claude Code")) == nil)
        #expect(observe.allowAhead(by: .guest(of: dev, named: "dev")) == nil)
        let paired = AgentClient(key: "remote:mac-1:identifier \"x\"", kind: .team, name: "claude-code on Studio")
        #expect(observe.allowAhead(by: paired)?.client == paired.key)

        let question = ApprovalRequest(
            sequence: 1, client: Self.claude, session: .process(owner), subject: observe, createdAt: .now)
        #expect(question.ticket.allowAhead == observe.allowAhead(by: Self.claude))
    }
}
