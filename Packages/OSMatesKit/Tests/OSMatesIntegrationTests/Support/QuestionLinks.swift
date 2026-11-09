import AppKit
import ApplicationServices
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization
import Testing

final class QuestionReplies: Sendable {
    private let latest = Mutex("No MCP call yet")

    func call(_ session: MCPSession, _ tool: String, _ arguments: [String: Any]) throws -> [String: Any] {
        latest.withLock { $0 = "\(tool) pending: \(arguments)" }
        do {
            let reply = try session.call(tool, arguments)
            let data = try JSONSerialization.data(withJSONObject: reply, options: [.prettyPrinted, .sortedKeys])
            latest.withLock { $0 = String(decoding: data, as: UTF8.self) }
            Attachment.record(data, named: "\(tool)-reply.json")
            return reply
        } catch {
            latest.withLock { $0 = "\(tool): \(error)" }
            Attachment.record(snapshot, named: "mcp-error.txt")
            throw error
        }
    }

    var snapshot: String { latest.withLock { $0 } }
}

struct QuestionWindow {
    let application: NSRunningApplication
    let question: ApprovalRequest
    let environment: IntegrationEnvironment
    let replies: QuestionReplies

    var root: AXUIElement { AXUIElementCreateApplication(application.processIdentifier) }

    private struct DisplayedQuestion: Equatable {
        let title: String
        let details: Set<String>

        // These guest checks use the app's English titles and exact displayed paths and endpoints.
        init?(_ question: ApprovalRequest) {
            let client: String
            switch question.client.kind {
            case .unidentified: client = "an unidentified program"
            case .guest: client = question.client.name
            case .adHoc, .unsigned: client = "“\(question.client.name)” (unverified)"
            case .team, .apple:
                client =
                    question.client.organization.map { "“\(question.client.name)” by \($0)" }
                    ?? "“\(question.client.name)”"
            case .remote: client = "token “\(question.client.name)”"
            }
            switch question.subject {
            case .grant(let grant):
                guard let machine = grant.machineName else { return nil }
                title = "Allow \(client) to use “\(machine)”?"
                details = []
            case .copy(let copy):
                title =
                    copy.direction == .toGuest
                    ? "Allow \(client) to copy a file from this Mac to “\(copy.machineName)”?"
                    : "Allow \(client) to copy a file from “\(copy.machineName)” to this Mac?"
                details = [
                    GuestText.escaped((copy.hostPath as NSString).abbreviatingWithTildeInPath),
                    GuestText.escaped(copy.guestPath),
                ]
            case .forward(let forward):
                title = "Allow \(client) to forward this Mac's ports to “\(forward.machineName)”?"
                details = Set(
                    forward.forwards.map {
                        let port = $0.transport == .udp ? "\($0.hostPort) (UDP)" : "\($0.hostPort)"
                        return "localhost:\(port) on this Mac to \($0.guest.endpoint($0.guestPort)) in the guest"
                    })
            default: return nil
            }
        }
    }

    private func matches(
        _ expected: DisplayedQuestion, in subtree: AXUIElement, errors: (String) -> Void
    ) -> Bool {
        guard let title = Accessibility.element("question.title", in: subtree, errors: errors),
            Accessibility.value(of: title) == expected.title
        else {
            errors("Expected title: \(expected.title)")
            return false
        }
        var queue = [subtree]
        var values = Set<String>()
        var seen = 0
        while !queue.isEmpty, seen < 5000 {
            let element = queue.removeFirst()
            seen += 1
            if (Accessibility.attribute(element, kAXIdentifierAttribute, errors: errors) as String?) == "question.mac" {
                errors("The displayed question belongs to a remote Mac")
                return false
            }
            if let value = Accessibility.value(of: element) { values.insert(value) }
            queue += (Accessibility.attribute(element, kAXChildrenAttribute, errors: errors) as [AXUIElement]?) ?? []
        }
        guard queue.isEmpty, expected.details.isSubset(of: values) else {
            errors(
                "Missing question details: \(expected.details.subtracting(values).sorted()); remaining nodes: \(queue.count)"
            )
            return false
        }
        if case .forward = question.subject {
            let forwards = Set(values.filter { $0.hasPrefix("localhost:") && $0.hasSuffix(" in the guest") })
            guard forwards == expected.details else {
                errors("Displayed forwards differ: \(forwards.sorted())")
                return false
            }
        }
        return true
    }

    func waitForElement(_ identifier: String, timeout: Duration = .seconds(30), expectsAbsent: Bool = false)
        async throws -> AXUIElement?
    {
        var errors = Set<String>()
        let deadline = ContinuousClock.now + timeout
        try #require(!expectsAbsent || identifier == "question.window", "Only question dismissal can expect absence")
        while ContinuousClock.now < deadline {
            if let subtree = Accessibility.element("question.window", in: root, errors: { errors.insert($0) }) {
                if expectsAbsent {
                    record("Unexpected \(identifier)", errors: errors)
                    return subtree
                }
                guard let expected = DisplayedQuestion(question) else {
                    record("Cannot establish this question's displayed identity", errors: errors)
                    Issue.record("Unsupported question identity: \(question.id)")
                    return nil
                }
                if matches(expected, in: subtree, errors: { errors.insert($0) }) {
                    do {
                        let decoder = JSONDecoder()
                        decoder.dateDecodingStrategy = .iso8601
                        let listed = try environment.run(environment.cli, "agents", "list", "--json")
                        let permissions = try decoder.decode(AgentPermissions.self, from: Data(listed.utf8))
                        let candidates = permissions.questions.filter {
                            $0.state == .pending && DisplayedQuestion($0) == expected
                        }
                        guard candidates.count == 1, candidates.first == question else {
                            record(
                                "Displayed identity does not uniquely identify the selected pending question",
                                errors: errors)
                            Issue.record("Ambiguous or changed question identity: \(question.id)")
                            return nil
                        }
                        if let found = Accessibility.element(identifier, in: subtree, errors: { errors.insert($0) }),
                            matches(expected, in: subtree, errors: { errors.insert($0) })
                        {
                            return found
                        }
                    } catch {
                        record("Could not verify the pending question: \(error)", errors: errors)
                        throw error
                    }
                }
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        if !expectsAbsent {
            record("Timed out verifying the question and finding \(identifier)", errors: errors)
            Issue.record("Could not verify \(question.id) and find \(identifier)")
        }
        return nil
    }

    func record(_ reason: String, errors: Set<String> = []) {
        let text = """
            \(reason)
            question: \(question)
            application PID: \(application.processIdentifier)
            bundle: \(String(describing: application.bundleURL))
            active: \(application.isActive), terminated: \(application.isTerminated)
            AX errors: \(errors.sorted().joined(separator: "\n"))
            \(Accessibility.dump(root))
            """
        Attachment.record(text, named: "question-window.txt")
        environment.recordQuestions(replies: replies)
    }
}

extension IntegrationEnvironment {
    func recordQuestions(replies: QuestionReplies) {
        do {
            Attachment.record(try run(cli, "agents", "list", "--json"), named: "pending-questions.json")
        } catch {
            Attachment.record(String(describing: error), named: "pending-questions-error.txt")
        }
        Attachment.record(replies.snapshot, named: "question-mcp-reply.txt")
    }

    // NSWorkspace gives a bundle's URL with a trailing slash, which an app's URL made from a path lacks.
    static func bundleFolder(_ url: URL) -> URL {
        URL(filePath: url.resolvingSymlinksInPath().path(percentEncoded: false), directoryHint: .isDirectory)
            .standardizedFileURL
    }

    func openQuestion(
        session: MCPSession, machine: String, replies: QuestionReplies,
        matching subject: (ApprovalSubject) -> Bool, timeout: Duration = .seconds(30)
    ) async throws -> QuestionWindow? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let machineID = try #require(try info(of: machine).configuration).id
        let deadline = ContinuousClock.now + timeout
        do {
            while ContinuousClock.now < deadline {
                let listed = try run(cli, "agents", "list", "--json")
                let permissions = try decoder.decode(AgentPermissions.self, from: Data(listed.utf8))
                let matches = permissions.questions.filter {
                    $0.state == .pending && $0.session.process?.processIdentifier == session.processIdentifier
                        && $0.subject.target == .machine(machineID) && subject($0.subject)
                }
                try #require(matches.count <= 1, "More than one matching question: \(matches)")
                if let question = matches.first {
                    let application = try await NSWorkspace.shared.open(
                        [question.id.url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
                    let window = QuestionWindow(
                        application: application, question: question, environment: self, replies: replies)
                    guard let bundle = application.bundleURL, Self.bundleFolder(bundle) == Self.bundleFolder(app) else {
                        window.record("Opened an unexpected application")
                        Issue.record(
                            "The question opened in \(String(describing: application.bundleURL)), expected \(app)")
                        return nil
                    }
                    return window
                }
                try await Task.sleep(for: .milliseconds(250))
            }
        } catch {
            recordQuestions(replies: replies)
            throw error
        }
        recordQuestions(replies: replies)
        return nil
    }
}
