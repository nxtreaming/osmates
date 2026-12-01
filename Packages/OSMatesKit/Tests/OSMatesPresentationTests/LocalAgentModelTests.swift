import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesPresentation

// The Agent window's conversation with the person's own agent (ADR-0200).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct LocalAgentModelTests {
    static let claude = LocalAgentProgram(name: "Claude Code", executable: "/opt/homebrew/bin/claude-agent-acp")
    static let codex = LocalAgentProgram(name: "Codex", executable: "/opt/homebrew/bin/codex-acp")
    static let ubuntu = LocalAgentModel.Machine(id: VirtualMachineID(), name: "ubuntu")

    let suite = "com.osmates.tests.local-agent.\(UUID().uuidString)"

    func model(
        _ agents: FakeLocalAgents, machine: LocalAgentModel.Machine? = nil
    ) -> LocalAgentModel {
        LocalAgentModel(
            machine: machine,
            dependencies: LocalAgentModel.Dependencies(
                agents: agents, finder: agents,
                server: { profile in
                    LocalAgentServer(
                        name: "osmates", command: "/Applications/OSMates.app/Contents/Helpers/osmates",
                        arguments: ["mcp", "--profile", profile.rawValue])
                },
                preference: LocalAgentPreference(suite: suite)),
            home: "/Users/me")
    }

    func clean() {
        UserDefaults().removePersistentDomain(forName: suite)
    }

    func started(_ agents: FakeLocalAgents, machine: LocalAgentModel.Machine? = nil) async throws -> (
        LocalAgentModel, FakeLocalAgentConnection
    ) {
        let model = model(agents, machine: machine)
        await model.findPrograms()
        await model.start()
        return (model, try #require(agents.connection))
    }

    @Test func itOffersTheAgentsFoundAndRemembersTheChoice() async throws {
        defer { clean() }
        let agents = FakeLocalAgents(found: [Self.claude, Self.codex])
        let first = model(agents)
        await first.findPrograms()
        #expect(first.programs == [Self.claude, Self.codex])
        #expect(first.program == Self.claude)
        #expect(first.folder == "/Users/me")
        first.program = Self.codex
        first.profile = .operator
        first.folder = "/Users/me/work"
        let second = model(agents)
        await second.findPrograms()
        #expect(second.program == Self.codex)
        #expect(second.profile == .operator)
        #expect(second.folder == "/Users/me/work")
    }

    @Test func aChosenProgramJoinsTheList() async throws {
        defer { clean() }
        let agents = FakeLocalAgents()
        let model = model(agents)
        await model.findPrograms()
        #expect(model.programs.isEmpty && model.program == nil && !model.canStart)
        model.choose(executable: "/Users/me/bin/my-agent", arguments: ["acp"])
        #expect(
            model.program
                == LocalAgentProgram(name: "my-agent", executable: "/Users/me/bin/my-agent", arguments: ["acp"]))
        let again = self.model(agents)
        await again.findPrograms()
        #expect(again.programs == [model.program].compactMap { $0 })
    }

    @Test func startOpensASessionWithOSMatesToolsOfTheProfile() async throws {
        defer { clean() }
        let agents = FakeLocalAgents(found: [Self.claude])
        let model = model(agents)
        model.profile = .readOnly
        await model.findPrograms()
        await model.start()
        let connection = try #require(agents.connection)
        #expect(model.phase == .ready)
        #expect(model.session == LocalAgentSessionID("sess-1"))
        #expect(agents.connectedFolders == ["/Users/me"])
        #expect(connection.servers.first?.first?.arguments == ["mcp", "--profile", "read-only"])
        #expect(!model.canSend)
    }

    @Test func anAgentThatDoesNotStartLeavesTheFormWithWhy() async throws {
        defer { clean() }
        let agents = FakeLocalAgents(found: [Self.claude])
        agents.failConnecting(with: .cannotStart(program: "Claude Code", reason: "no such file"))
        let model = model(agents)
        await model.findPrograms()
        await model.start()
        #expect(model.phase == .idle)
        #expect(model.failure == .cannotStart(program: "Claude Code", reason: "no such file"))
        #expect(model.canStart)
    }

    @Test func anAgentThatWantsItsSignInIsEndedWithWhy() async throws {
        defer { clean() }
        let agents = FakeLocalAgents(found: [Self.claude])
        agents.failNewSessions(with: .needsSignIn)
        let model = model(agents)
        await model.findPrograms()
        await model.start()
        #expect(model.phase == .idle && model.failure == .needsSignIn && !model.isConnected)
        #expect(agents.connection?.isClosed == true)
    }

    @Test func aTurnShowsWhatTheAgentSaysAndDoes() async throws {
        defer { clean() }
        let agents = FakeLocalAgents(found: [Self.claude])
        let (model, connection) = try await started(agents, machine: Self.ubuntu)
        model.draft = "  Install nginx  "
        #expect(model.canSend)
        let turn = Task { await model.send() }
        try await eventually(timeout: .seconds(5)) { connection.isInTurn }
        #expect(model.isWorking && !model.canSend)
        #expect(connection.prompts.first?.prompt.text == "Install nginx")
        #expect(connection.prompts.first?.prompt.links == [Self.ubuntu.link])
        let session = LocalAgentSessionID("sess-1")
        let call = LocalAgentToolCall(id: "c1", title: "vm_exec", kind: .execute, status: .pending)
        connection.emit(.update(session, .thought("Plan", message: nil)))
        connection.emit(.update(session, .plan([LocalAgentPlanEntry(content: "Install")])))
        connection.emit(.update(session, .agentText("Install", message: "m1")))
        connection.emit(.update(session, .agentText("ing", message: "m1")))
        connection.emit(.update(session, .toolCall(call)))
        connection.emit(.update(session, .toolCallUpdate(.init(id: "c1", status: .completed))))
        connection.emit(.update(session, .plan([LocalAgentPlanEntry(content: "Install", status: .completed)])))
        connection.emit(.update(LocalAgentSessionID("other"), .agentText("elsewhere", message: nil)))
        connection.emit(.update(session, .title("Nginx")))
        try await eventually(timeout: .seconds(5)) { model.title == "Nginx" }
        connection.endTurn(.endTurn)
        await turn.value
        var done = call
        done.status = .completed
        #expect(
            model.entries.map(\.content) == [
                .person("Install nginx"), .thought("Plan", message: nil),
                .plan([LocalAgentPlanEntry(content: "Install", status: .completed)]),
                .agent("Installing", message: "m1"), .toolCall(done),
            ])
        #expect(!model.isWorking)
        model.draft = "Then start it"
        let second = Task { await model.send() }
        try await eventually(timeout: .seconds(5)) { connection.prompts.count == 2 }
        #expect(connection.prompts[1].prompt.links.isEmpty)
        connection.endTurn(.maxTokens)
        await second.value
        #expect(model.entries.last?.content == .stopped(.maxTokens))
    }

    @Test func theAgentsQuestionWaitsForAnAnswerAndEscapeRefuses() async throws {
        defer { clean() }
        let agents = FakeLocalAgents(found: [Self.claude])
        let (model, connection) = try await started(agents)
        let session = LocalAgentSessionID("sess-1")
        let options = [
            LocalAgentPermission.Option(id: "yes", name: "Allow", kind: .allowOnce),
            LocalAgentPermission.Option(id: "no", name: "Reject", kind: .rejectOnce),
        ]
        let first = LocalAgentPermission(id: 1, session: session, toolCall: .init(id: "c1"), options: options)
        let second = LocalAgentPermission(id: 2, session: session, toolCall: .init(id: "c2"), options: options)
        let stray = LocalAgentPermission(
            id: 3, session: LocalAgentSessionID("old"), toolCall: .init(id: "c3"), options: options)
        connection.emit(.permission(first))
        connection.emit(.permission(second))
        connection.emit(.permission(stray))
        try await eventually(timeout: .seconds(5)) { model.permissions.count == 2 && connection.answers.count == 1 }
        #expect(connection.answers.first.map { [$0.0] } == [3])
        #expect(model.permission == first)
        await model.answer(first, with: options[0])
        #expect(model.permission == second)
        await model.answer(second, with: nil)
        #expect(model.permission == nil)
        #expect(connection.answers.dropFirst().map(\.0) == [1, 2])
        #expect(connection.answers.dropFirst().map(\.1) == ["yes", "no"])
    }

    @Test func escapeNeverPicksALastingRefusal() async throws {
        defer { clean() }
        let agents = FakeLocalAgents(found: [Self.claude])
        let (model, connection) = try await started(agents)
        let question = LocalAgentPermission(
            id: 4, session: LocalAgentSessionID("sess-1"), toolCall: .init(id: "c1"),
            options: [
                .init(id: "yes", name: "Allow", kind: .allowOnce),
                .init(id: "never", name: "Never", kind: .rejectAlways),
            ])
        connection.emit(.permission(question))
        try await eventually(timeout: .seconds(5)) { model.permission != nil }
        #expect(model.permission?.refusal == nil)
        await model.answer(question, with: nil)
        #expect(model.permission == nil)
        #expect(connection.answers.map(\.0) == [4])
        #expect(connection.answers.map(\.1) == [nil])
    }

    @Test func aWithdrawnQuestionCloses() async throws {
        defer { clean() }
        let agents = FakeLocalAgents(found: [Self.claude])
        let (model, connection) = try await started(agents)
        let question = LocalAgentPermission(
            id: 7, session: LocalAgentSessionID("sess-1"), toolCall: .init(id: "c1"),
            options: [.init(id: "yes", name: "Allow", kind: .allowOnce)])
        connection.emit(.permission(question))
        try await eventually(timeout: .seconds(5)) { model.permission != nil }
        #expect(model.permission?.refusal == nil)
        connection.emit(.permissionWithdrawn(7))
        try await eventually(timeout: .seconds(5)) { model.permission == nil }
    }

    @Test func stopCancelsTheTurnAndItsUnfinishedCalls() async throws {
        defer { clean() }
        let agents = FakeLocalAgents(found: [Self.claude])
        let (model, connection) = try await started(agents)
        let session = LocalAgentSessionID("sess-1")
        model.draft = "Delete the logs"
        let turn = Task { await model.send() }
        try await eventually(timeout: .seconds(5)) { connection.isInTurn }
        connection.emit(.update(session, .toolCall(LocalAgentToolCall(id: "c1", title: "rm", status: .inProgress))))
        connection.emit(
            .permission(
                LocalAgentPermission(
                    id: 1, session: session, toolCall: .init(id: "c1"),
                    options: [.init(id: "yes", name: "Allow", kind: .allowOnce)])))
        try await eventually(timeout: .seconds(5)) { model.permission != nil && model.entries.count == 2 }
        await model.stop()
        await turn.value
        #expect(connection.cancels == [session])
        #expect(model.permission == nil)
        #expect(
            model.entries.map(\.content) == [
                .person("Delete the logs"),
                .toolCall(LocalAgentToolCall(id: "c1", title: "rm", status: .cancelled)),
                .stopped(.cancelled),
            ])
        #expect(!model.isWorking)
    }

    @Test func anAgentThatQuitsEndsTheConversationWithItsStatus() async throws {
        defer { clean() }
        let agents = FakeLocalAgents(found: [Self.claude])
        let (model, connection) = try await started(agents)
        model.draft = "Go"
        let turn = Task { await model.send() }
        try await eventually(timeout: .seconds(5)) { connection.isInTurn }
        let exit = LocalAgentExit(status: 1, errors: "panic\n")
        connection.exit(exit)
        await turn.value
        try await eventually(timeout: .seconds(5)) { model.phase == .ended(exit) }
        #expect(!model.isConnected && model.canStart && !model.canSend)
        #expect(model.entries.last?.content == .failure(.quit(exit)))
    }

    @Test func earlierConversationsLoadWithTheirHistoryOrResume() async throws {
        defer { clean() }
        let older = LocalAgentSessionSummary(
            id: LocalAgentSessionID("a"), folder: "/Users/me", title: "Old", updated: Date(timeIntervalSince1970: 1))
        let newer = LocalAgentSessionSummary(
            id: LocalAgentSessionID("b"), folder: "/Users/me", title: "New", updated: Date(timeIntervalSince1970: 2))
        let loading = FakeLocalAgents(
            found: [Self.claude], info: LocalAgentInfo(name: "Fake", canLoadSessions: true, canListSessions: true))
        let (model, connection) = try await started(loading)
        connection.list([older, newer])
        await model.refreshSessions()
        #expect(model.sessions == [newer, older])
        #expect(model.canReopen)
        await model.reopen(older)
        connection.emit(.update(LocalAgentSessionID("a"), .userText("Fix it", message: nil)))
        try await eventually(timeout: .seconds(5)) { model.entries.count == 1 }
        #expect(connection.loaded == [LocalAgentSessionID("a")])
        #expect(model.session == LocalAgentSessionID("a") && model.title == "Old")

        let resuming = FakeLocalAgents(
            found: [Self.claude], info: LocalAgentInfo(name: "Fake", canResumeSessions: true, canListSessions: true))
        let (other, second) = try await started(resuming)
        await other.reopen(newer)
        #expect(second.resumed == [LocalAgentSessionID("b")] && second.loaded.isEmpty)

        let neither = FakeLocalAgents(found: [Self.claude], info: LocalAgentInfo(name: "Fake", canListSessions: true))
        let (plain, _) = try await started(neither)
        #expect(!plain.canReopen)
    }

    @Test func endClosesTheAgent() async throws {
        defer { clean() }
        let agents = FakeLocalAgents(found: [Self.claude])
        let (model, connection) = try await started(agents)
        await model.end()
        #expect(connection.isClosed)
        #expect(model.phase == .idle && !model.isConnected && model.session == nil)
    }
}
