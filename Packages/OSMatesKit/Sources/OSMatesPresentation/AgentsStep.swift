import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// The welcome's agents page over Settings > Agents' model and sheet, for the apps found on this Mac, and the question
// an agent asks while the welcome's last page shows (ADR-0236).
@MainActor
@Observable
public final class AgentsStep {
    public let apps: AgentAppsModel
    @ObservationIgnored private let questions: AgentQuestions?

    init(apps: AgentAppsModel, questions: AgentQuestions?) {
        self.apps = apps
        self.questions = questions
    }

    public var found: [AgentApp] { apps.apps(.yes) }

    public var connected: [AgentApp] { found.filter(\.isConnected) }

    // Something to ask: an app here that is not connected yet.
    public var offersConnect: Bool { !found.isEmpty && connected.isEmpty }

    // With no app found there is nothing to connect, so the page lets the person on.
    public var canContinue: Bool { found.isEmpty || !connected.isEmpty }

    public var question: WaitingQuestion? { questions?.current }

    public func connect(_ app: AgentApp) async {
        await apps.connect(app)
    }

    public func change(_ app: AgentApp) async {
        await apps.change(app)
    }

    func refresh() async {
        await apps.refresh()
    }
}
