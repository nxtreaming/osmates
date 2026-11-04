import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// The questions osmatesd has for the person, which the app's sheet answers one at a time (ADR-0077 point 7). The app
// tells the person through `Alerts` when it is not in front.
@MainActor
@Observable
public final class ApprovalModel {
    public struct Timing: Sendable {
        public var poll: Duration
        public var retry: Duration

        public init(poll: Duration = .seconds(25), retry: Duration = .seconds(2)) {
            self.poll = poll
            self.retry = retry
        }
    }

    // What the app does beside the sheet: a notification whose only action is Don't Allow, and a bounce of its icon.
    public struct Alerts {
        public var announce: @MainActor (ApprovalRequest) -> Void
        public var withdraw: @MainActor (ApprovalID) -> Void

        public init(
            announce: @escaping @MainActor (ApprovalRequest) -> Void = { _ in },
            withdraw: @escaping @MainActor (ApprovalID) -> Void = { _ in }
        ) {
            self.announce = announce
            self.withdraw = withdraw
        }
    }

    // Open questions, oldest first.
    public private(set) var questions: [ApprovalRequest] = []
    public private(set) var failure: (any Error)?
    // The question a link or a notification asked for, which comes first while it is open.
    private var requested: ApprovalID?
    @ObservationIgnored private var after: UInt64?
    @ObservationIgnored private let access: any AgentAccessService
    @ObservationIgnored private let alerts: Alerts
    @ObservationIgnored private let timing: Timing
    @ObservationIgnored private var following: Task<Void, Never>?

    public init(access: any AgentAccessService, alerts: Alerts = Alerts(), timing: Timing = Timing()) {
        self.access = access
        self.alerts = alerts
        self.timing = timing
    }

    // The sheet's question.
    public var current: ApprovalRequest? {
        requested.flatMap { id in questions.first { $0.id == id } } ?? questions.first
    }

    // The others that wait, which the sheet counts.
    public var waiting: Int {
        max(0, questions.count - 1)
    }

    // Once for the app's life, in a task the model owns, also while no window shows (ADR-0111).
    @discardableResult
    public func follow() -> Task<Void, Never> {
        if let following { return following }
        let following = Task { await run() }
        self.following = following
        return following
    }

    // Follows osmatesd's questions for as long as the app runs; osmatesd opens the app when nobody follows them.
    public func run() async {
        while !Task.isCancelled {
            do {
                let changed = try await access.approvals(after: after, waiting: timing.poll)
                failure = nil
                take(changed)
            } catch is CancellationError {
                return
            } catch {
                failure = error
                try? await Task.sleep(for: timing.retry)
            }
        }
    }

    func take(_ changed: [ApprovalRequest]) {
        for question in changed {
            after = max(after ?? 0, question.sequence)
            let known = questions.firstIndex { $0.id == question.id }
            switch (question.state, known) {
            case (.pending, nil):
                questions.append(question)
                alerts.announce(question)
            case (.pending, let index?):
                questions[index] = question
            case (_, let index?):
                questions.remove(at: index)
                alerts.withdraw(question.id)
            case (_, nil):
                break
            }
        }
    }

    // osmates://approval/<id>, from a client's link or a click on the notification: that question comes forward.
    // Anything else, and a question that is no longer open, changes nothing.
    @discardableResult
    public func open(_ url: URL) -> Bool {
        guard let id = ApprovalID(url: url) else { return false }
        return show(id)
    }

    @discardableResult
    public func show(_ id: ApprovalID) -> Bool {
        guard questions.contains(where: { $0.id == id }) else { return false }
        requested = id
        return true
    }

    public func answer(_ id: ApprovalID, with answer: ApprovalAnswer) async throws {
        try await access.answer(id, with: answer)
        questions.removeAll { $0.id == id }
        if requested == id {
            requested = nil
        }
        alerts.withdraw(id)
    }
}

// What the sheet says of the asking client beside its signature: what an MCP client reported, or that the session runs
// `osmates agent`, whose command line carries no name its program declares (ADR-0143 point 9).
public enum ClientClaim: Hashable, Sendable {
    case reported(String)
    case commands
}

extension ApprovalRequest {
    public var claim: ClientClaim? {
        switch transport {
        case .command: .commands
        case .mcp, .http, .device: client.reportedName.map(ClientClaim.reported)
        }
    }
}

// What the sheet offers for a question: the scopes ticked to start with, the durations and the folder of a copy.
public struct ApprovalChoices: Hashable, Sendable {
    public var scopes: Set<AgentScope>
    public var duration: GrantDuration?
    // For a copy: nil allows this copy only.
    public var folder: String?

    public init(for question: ApprovalRequest) {
        switch question.subject {
        case .grant(let grant): scopes = grant.needed
        default: scopes = []
        }
        duration = question.durations.first
        folder = nil
    }

    // Scopes that joined the question while it shows come ticked; what the person unticked stays so.
    public mutating func join(_ subject: ApprovalSubject, after earlier: ApprovalSubject) {
        guard case .grant(let grant) = subject, case .grant(let shown) = earlier else { return }
        scopes.formUnion(grant.needed.subtracting(shown.needed))
    }

    // Allow grants what is ticked, so a grant needs a scope ticked; Don't Allow refuses them all.
    public func canAllow(_ question: ApprovalRequest) -> Bool {
        if case .grant = question.subject { return !scopes.isEmpty }
        return true
    }

    // What Allow answers: a grant for the chosen time, a copy once or its folder for the chosen time, and the rest for
    // the one operation.
    public func answer(to question: ApprovalRequest) -> ApprovalAnswer {
        switch question.subject {
        case .grant: .allow(duration: duration ?? .session, scopes: scopes, shown: question.sequence)
        case .copy: .allow(duration: folder == nil ? nil : duration ?? .session, folder: folder)
        case .hostFile, .deleteMachine, .useAgain, .forward: .allow(duration: nil)
        }
    }
}
