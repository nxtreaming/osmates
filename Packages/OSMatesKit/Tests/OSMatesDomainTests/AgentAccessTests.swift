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
        #expect(AgentOperation.hostFile("/Users/dat/Downloads/win.iso", for: "installs dev").scopes.isEmpty)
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
                executable: "/Users/dat/.local/share/claude/versions/2.1.296", identifier: "com.anthropic.claude-code",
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

    @Test func parsingRefusesAnythingElse() {
        for text in [
            "osmates://approval/apr-0123456789ab?answer=allow", "osmates://approval/apr-0123456789ab#allow",
            "osmates://approval/apr-0123456789ab/allow", "osmates://dev/info", "osmates://approval/",
            "https://approval/apr-0123456789ab", "osmates://user@approval/apr-0123456789ab",
            "osmates://approval:80/apr-0123456789ab",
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
}
