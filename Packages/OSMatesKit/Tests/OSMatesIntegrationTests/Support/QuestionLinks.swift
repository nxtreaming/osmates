import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain

// The Agent Question window opens itself only while OSMates is active; with the terminal in front the person clicks the
// notification, which opens the question's link in the app. A suite opens the open question's link the same way, which
// makes OSMates active, before it presses the window's buttons (ADR-0155 point 11).
extension IntegrationEnvironment {
    @discardableResult
    func openQuestion(timeout: Duration = .seconds(30)) async throws -> ApprovalID? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let listed = try run(cli, "agents", "list", "--json")
            let permissions = try decoder.decode(AgentPermissions.self, from: Data(listed.utf8))
            if let question = permissions.questions.first(where: { $0.state == .pending }) {
                _ = try await NSWorkspace.shared.open(
                    [question.id.url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
                return question.id
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        return nil
    }
}
