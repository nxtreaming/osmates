import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import Synchronization
import Testing

// The app's side of questions: it shows them one at a time, and a link only brings one forward (ADR-0077 point 7).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct ApprovalModelTests {
    final class Questions: AgentAccessService, Sendable {
        let pending = Mutex<[[ApprovalRequest]]>([])
        let answers = Mutex<[(ApprovalID, ApprovalAnswer)]>([])
        let asked = Mutex(0)

        func permissions() async throws -> AgentPermissions { AgentPermissions() }
        func grant(_ request: GrantRequest) async throws -> PermissionGrant { throw CancellationError() }
        func revoke(_ request: RevokeRequest) async throws -> Int { 0 }
        func setClientProfile(_ request: ClientProfileRequest) async throws -> AgentPermissions { AgentPermissions() }
        func approvals(after sequence: UInt64?, waiting wait: Duration) async throws -> [ApprovalRequest] {
            asked.withLock { $0 += 1 }
            let next = pending.withLock { $0.isEmpty ? nil : $0.removeFirst() }
            guard let next else {
                try await Task.sleep(for: .seconds(30))
                return []
            }
            return next
        }
        func answer(_ id: ApprovalID, with answer: ApprovalAnswer) async throws {
            answers.withLock { $0.append((id, answer)) }
        }
        func waitForApproval(_ id: ApprovalID, waiting wait: Duration) async throws -> ApprovalOutcome { .denied }
        func machineAccess() async throws -> [MachineAccess] { [] }
    }

    static func question(_ sequence: UInt64, state: ApprovalState = .pending, id: ApprovalID = ApprovalID())
        -> ApprovalRequest
    {
        ApprovalRequest(
            id: id, sequence: sequence, client: AgentClient(key: "k", kind: .team, name: "claude-code"),
            session: .process(MachineOwner(processIdentifier: 5, startedAt: Date(timeIntervalSince1970: 1))),
            subject: .useAgain(machine: VirtualMachineID(), name: "dev"), createdAt: .now, state: state)
    }

    // A command line carries no name its program declares, so the window says it uses the command line instead, even
    // for a client that reported a name over MCP before (ADR-0143 point 9).
    @Test func aCommandSessionSaysSo() {
        var question = Self.question(1)
        question.client.reportedName = "Claude Code"
        #expect(question.claim == .reported("Claude Code"))

        question.transport = .command
        #expect(question.claim == .commands)

        question.transport = .mcp
        question.client.reportedName = nil
        #expect(question.claim == nil)
    }

    @Test func showsQuestionsOneAtATimeAndALinkBringsOneForward() async throws {
        let first = Self.question(1)
        let second = Self.question(2)
        let questions = Questions()
        questions.pending.withLock { $0 = [[first, second]] }
        var announced: [ApprovalID] = []
        let model = ApprovalModel(
            access: questions, alerts: ApprovalModel.Alerts(announce: { announced.append($0.id) }))
        let run = Task { await model.run() }
        while model.questions.count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(model.current?.id == first.id && model.questions.count == 2)
        #expect(announced == [first.id, second.id])
        #expect(model.open(second.id.url))
        #expect(model.current?.id == second.id)
        #expect(!model.open(URL(string: "osmates://approval/apr-000000000000?allow=1")!))

        try await model.answer(second.id, with: .deny)
        #expect(model.current?.id == first.id)
        #expect(questions.answers.withLock { $0.map(\.0) } == [second.id])
        run.cancel()
    }

    // ADR-0111: the app follows questions from its launch to its quit, also while no window shows.
    @Test func followsOnce() async throws {
        let questions = Questions()
        questions.pending.withLock { $0 = [[Self.question(1)]] }
        let model = ApprovalModel(access: questions)
        let caller = Task { model.follow() }
        let following = await caller.value
        caller.cancel()

        #expect(model.follow() == following)
        while model.questions.isEmpty || questions.asked.withLock({ $0 }) < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(100))
        // One stream asks for the question, then waits; a second stream would have asked too.
        #expect(questions.asked.withLock { $0 } == 2)
        #expect(!following.isCancelled)
        following.cancel()
    }

    @Test func aQuestionAnsweredElsewhereGoes() async throws {
        let id = ApprovalID()
        let questions = Questions()
        questions.pending.withLock { $0 = [[Self.question(1, id: id)], [Self.question(2, state: .denied, id: id)]] }
        var withdrawn: [ApprovalID] = []
        let model = ApprovalModel(access: questions, alerts: ApprovalModel.Alerts(withdraw: { withdrawn.append($0) }))
        let run = Task { await model.run() }
        while withdrawn.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.questions.isEmpty)
        run.cancel()
    }

    @Test func allowAnswersWhatTheSheetOffers() {
        let copy = ApprovalRequest(
            sequence: 1, client: AgentClient(key: "k", kind: .team, name: "codex"),
            session: .process(MachineOwner(processIdentifier: 5, startedAt: Date(timeIntervalSince1970: 1))),
            subject: .copy(
                CopyQuestion(
                    direction: .toMac, machine: VirtualMachineID(), machineName: "dev", guestPath: "/a",
                    hostPath: "/Users/dat/Downloads/a", folder: "/Users/dat/Downloads")),
            createdAt: .now)
        var choices = ApprovalChoices(for: copy)
        #expect(choices.answer(to: copy) == .allow(duration: nil))
        choices.folder = "/Users/dat/Downloads"
        choices.duration = .day
        #expect(choices.answer(to: copy) == .allow(duration: .day, folder: "/Users/dat/Downloads"))
    }

    // Allow grants only what is ticked, so nothing ticked allows nothing.
    @Test func allowNeedsAScopeTicked() {
        let grant = ApprovalRequest(
            sequence: 1, client: AgentClient(key: "k", kind: .team, name: "codex"),
            session: .process(MachineOwner(processIdentifier: 5, startedAt: Date(timeIntervalSince1970: 1))),
            subject: .grant(
                GrantQuestion(
                    target: .machine(VirtualMachineID()), machineName: "dev", needed: [.execAdmin],
                    offered: Set(AgentScope.allCases))),
            createdAt: .now)
        var choices = ApprovalChoices(for: grant)
        #expect(choices.canAllow(grant))
        choices.scopes = []
        #expect(!choices.canAllow(grant))
        #expect(ApprovalChoices(for: Self.question(1)).canAllow(Self.question(1)))
    }

    // A scope that joins the shown question comes ticked, and Allow names the question as it now is.
    @Test func aJoinedScopeComesTicked() {
        let shown = GrantQuestion(
            target: .machine(VirtualMachineID()), machineName: "dev", needed: [.observe, .input],
            offered: Set(AgentScope.allCases))
        var question = ApprovalRequest(
            sequence: 1, client: AgentClient(key: "k", kind: .team, name: "codex"),
            session: .process(MachineOwner(processIdentifier: 5, startedAt: Date(timeIntervalSince1970: 1))),
            subject: .grant(shown), createdAt: .now)
        var choices = ApprovalChoices(for: question)
        choices.scopes.remove(.input)
        choices.duration = .day
        var joined = shown
        joined.needed.insert(.execAdmin)
        question.subject = .grant(joined)
        question.sequence = 2

        choices.join(question.subject, after: .grant(shown))

        #expect(choices.scopes == [.observe, .execAdmin])
        #expect(choices.answer(to: question) == .allow(duration: .day, scopes: [.observe, .execAdmin], shown: 2))
    }
}
