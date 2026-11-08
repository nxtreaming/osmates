import Foundation
import OSMatesApplication
import OSMatesDomain
import XCTest

// The Agent Question window: Answer… and a question's link open it, or bring it back from the Dock, the library stays
// usable while it waits, closing it answers nothing, Escape is Don't Allow and Return allows nothing (ADR-0077 point 7,
// ADR-0155 point 11, probe P7).
final class AgentQuestionUITests: UITestCase {
    private static let helperDomain = "com.osmates.OSMates.Remote"
    private var app: XCUIApplication!
    private var made: [String] = []
    private var paired: String?

    override func setUp() async throws {
        app = await UITestSupport.launch()
    }

    override func tearDown() async throws {
        _ = try? UITestSupport.osmates("agents", "revoke", UITestSupport.runner)
        // Both ends of the pairing with itself: the Mac it reaches, and the test identity it let in.
        if let paired {
            _ = try? UITestSupport.osmates("remote", "unpair", paired)
            _ = try? UITestSupport.osmates("remote", "unpair", "OSMates UI test")
            _ = try? UITestSupport.osmates("remote", "set", "network", "off")
        }
        for name in made.reversed() {
            UITestSupport.remove(name)
        }
        await app?.terminate()
    }

    @MainActor
    private func machine() throws -> String {
        let name = UITestSupport.uniqueName()
        made.append(name)
        try UITestSupport.createMachine(name)
        return name
    }

    // An agent allowed on `allowed` asks about `other`, and waits for the answer.
    @MainActor
    private func ask(on allowed: String, about other: String, mac: String? = nil) throws -> (MCPSession, Int) {
        let session = try UITestSupport.mcpSession(on: allowed, mac: mac)
        return (session, try session.start("vm_info", ["vm": other]))
    }

    @MainActor
    func testAnswerOpensTheWindowAndEscapeIsDontAllow() throws {
        let name = try machine()
        let other = try machine()
        let window = UITestSupport.openAgents(app, section: "permissions")
        let question = UITestSupport.questionWindow(of: app)
        // Answer… in Permissions, after the window the question opened is closed.
        let (session, call) = try ask(on: name, about: other)
        defer { session.end() }
        XCTAssertTrue(question.waitForExistence(timeout: 20), "OSMates is active: the window opens itself")
        XCTAssertTrue(question.title.contains(other), question.title)
        question.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { !question.exists })

        let answer = window.buttons["agents.permissions.answer"].firstMatch
        XCTAssertTrue(answer.waitForExistence(timeout: 10), "closing it left the question waiting")
        answer.click()
        XCTAssertTrue(question.waitForExistence(timeout: 10))
        try UITestSupport.audit(app)
        question.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(question.exists, "Return allows nothing")
        question.typeKey(.escape, modifierFlags: [])
        let reply = try session.reply(to: call, of: "vm_info")
        XCTAssertTrue(reply.isError, "Escape is Don't Allow: \(reply.result)")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { !question.exists })
    }

    // A minimized window is not in front: a question that comes while the library is brings the window back at it.
    @MainActor
    func testANewQuestionBringsBackAMinimizedWindow() throws {
        let name = try machine()
        let first = try machine()
        let second = try machine()
        let (session, call) = try ask(on: name, about: first)
        defer { session.end() }
        let question = UITestSupport.questionWindow(of: app)
        XCTAssertTrue(question.waitForExistence(timeout: 20))
        question.typeKey("m", modifierFlags: .command)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { !question.isHittable })
        UITestSupport.sidebarRow("permissions", in: app).click()

        let (another, asked) = try ask(on: name, about: second)
        defer { another.end() }
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 20) { question.isHittable && question.title.contains(second) },
            question.title)
        question.buttons["question.deny"].click()
        XCTAssertTrue(try another.reply(to: asked, of: "vm_info").isError)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { question.title.contains(first) }, "the first still waits")
        question.buttons["question.deny"].click()
        XCTAssertTrue(try session.reply(to: call, of: "vm_info").isError)
    }

    // The library stays usable while a question waits: the person reads Activity, revokes a grant in Permissions, then
    // answers (design 2.5).
    @MainActor
    func testAQuestionWaitsWhileThePersonChecksActivityAndRevokes() throws {
        let name = try machine()
        let other = try machine()
        let library = UITestSupport.library(of: app)
        let (session, call) = try ask(on: name, about: other)
        defer { session.end() }
        let question = UITestSupport.questionWindow(of: app)
        XCTAssertTrue(question.waitForExistence(timeout: 20))

        UITestSupport.sidebarRow("activity", in: app).click()
        XCTAssertTrue(UITestSupport.activityTable(of: app, timeout: 10).exists)
        XCTAssertTrue(question.exists, "the question still waits")

        UITestSupport.sidebarRow("permissions", in: app).click()
        let row = library.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "agents.permissions.row", name)
        ).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        library.buttons["agents.permissions.revoke"].click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? UITestSupport.runnerGrants(on: name))?.isEmpty == true })
        XCTAssertTrue(question.exists)
        XCTAssertFalse(try UITestSupport.openQuestions().isEmpty)

        question.buttons["question.deny"].click()
        XCTAssertTrue(try session.reply(to: call, of: "vm_info").isError)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { !question.exists })
    }

    // A paired Mac's question, through this Mac paired with itself: it waits the same, names that Mac, and is answered
    // through it (ADR-0151 point 7).
    @MainActor
    func testAPairedMacsQuestionWaitsWhileThePersonChecksActivityAndRevokes() throws {
        let status = try UITestSupport.osmates("remote", "status")
        try XCTSkipIf(status.contains("This Network is on"), "This Network is on")
        let listed = try UITestSupport.osmates("remote", "devices", "--json")
        let devices = try JSONSerialization.jsonObject(with: Data(listed.utf8)) as? [String: Any]
        try XCTSkipIf(
            !((devices?["paired"] as? [Any] ?? []) + (devices?["reached"] as? [Any] ?? [])).isEmpty, "a Mac is paired")
        restoresDefault(Self.helperDomain, "OSMATES_REMOTE_TEST_OUTGOING_IDENTITY")
        restoresDefault(Self.helperDomain, "OSMATES_REMOTE_TEST_OUTGOING_NAME")
        for (key, value) in [
            ("OSMATES_REMOTE_TEST_OUTGOING_IDENTITY", "OSMates device (UI test)"),
            ("OSMATES_REMOTE_TEST_OUTGOING_NAME", "OSMates UI test"),
        ] {
            _ = try UITestSupport.run(
                URL(filePath: "/usr/bin/defaults"), ["write", Self.helperDomain, key, value])
        }
        _ = try UITestSupport.osmates("remote", "set", "network", "on")
        paired = "OSMates UI test"
        let mac = try UITestSupport.pairWithItself(app, in: self)
        paired = mac

        let name = try machine()
        let other = try machine()
        try UITestSupport.osmates(
            "agents", "allow", UITestSupport.runner, "--vm", name, "--scope", "observe", "--for", "24h")
        let (session, call) = try ask(on: name, about: other, mac: mac)
        defer { session.end() }
        // This Mac is the host too, so its own copy of the question comes first; the paired Mac's link brings that
        // Mac's forward.
        var waiting: ApprovalRequest?
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 20) {
                waiting = (try? UITestSupport.openQuestions())?.first
                return waiting != nil
            })
        let id = try XCTUnwrap(waiting?.id)
        let devicesNow =
            try JSONSerialization.jsonObject(
                with: Data(UITestSupport.osmates("remote", "devices", "--json").utf8)) as? [String: Any]
        let macID = try XCTUnwrap(
            ((devicesNow?["reached"] as? [[String: Any]])?.first?["id"] as? String).flatMap(RemoteDeviceID.init))
        try UITestSupport.open(RemoteApprovalLink(mac: macID, question: id).url)
        let question = UITestSupport.questionWindow(of: app)
        XCTAssertTrue(question.waitForExistence(timeout: 20))
        let onMac = question.descendants(matching: .any)["question.mac"].firstMatch
        XCTAssertTrue(onMac.waitForExistence(timeout: 10))
        XCTAssertTrue(UITestSupport.text(of: onMac).contains(mac))

        UITestSupport.sidebarRow("activity", in: app).click()
        XCTAssertTrue(UITestSupport.activityTable(of: app, timeout: 10).exists)
        UITestSupport.sidebarRow("permissions", in: app).click()
        let library = UITestSupport.library(of: app)
        let row = library.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "agents.permissions.row", name)
        ).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        library.buttons["agents.permissions.revoke"].click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? UITestSupport.runnerGrants(on: name))?.isEmpty == true })
        XCTAssertTrue(question.exists, "the paired Mac's question still waits")

        question.buttons["question.deny"].click()
        XCTAssertTrue(try session.reply(to: call, of: "vm_info").isError)
    }
}
