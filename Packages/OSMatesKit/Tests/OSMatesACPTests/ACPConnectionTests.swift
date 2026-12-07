import Foundation
import OSMatesACP
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

// ADR-0200, against https://agentclientprotocol.com/protocol/v1/.
@Suite(.timeLimit(.minutes(1))) struct ACPConnectionTests {
    static let program = LocalAgentProgram(name: "Fake", executable: "/usr/bin/true")
    static let server = LocalAgentServer(
        name: "osmates", command: "/Applications/OSMates.app/Contents/Helpers/osmates",
        arguments: ["mcp", "--profile", "operator"])

    final class Events: Sendable {
        private final class Seen: Sendable {
            let events = Mutex<[LocalAgentEvent]>([])
        }

        private let seen = Seen()
        private let reader: Task<Void, Never>

        init(_ connection: any LocalAgentConnection) {
            let seen = seen
            let events = connection.events
            reader = Task {
                for await event in events {
                    seen.events.withLock { $0.append(event) }
                }
            }
        }

        var all: [LocalAgentEvent] { seen.events.withLock { $0 } }

        var updates: [LocalAgentUpdate] {
            all.compactMap { if case .update(_, let update) = $0 { update } else { nil } }
        }

        var permissions: [LocalAgentPermission] {
            all.compactMap { if case .permission(let permission) = $0 { permission } else { nil } }
        }

        func waitFor(
            sourceLocation: SourceLocation = #_sourceLocation,
            _ condition: @escaping @Sendable ([LocalAgentEvent]) -> Bool
        ) async throws {
            try await eventually(timeout: .seconds(10), every: .milliseconds(5), sourceLocation: sourceLocation) {
                condition(all)
            }
        }
    }

    func connect(_ agent: FakeACPAgent) async throws -> any LocalAgentConnection {
        try await ACPLocalAgents(launcher: agent, clientVersion: "1.2.3").connect(Self.program, in: "/Users/me/work")
    }

    @Test func initializeOffersNoFileSystemOrTerminalAndReadsTheAgentsCapabilities() async throws {
        var options = FakeACPAgent.Options()
        options.capabilities = #"{"loadSession": true, "sessionCapabilities": {"list": {}, "resume": {}}}"#
        let agent = FakeACPAgent(options: options)
        let connection = try await connect(agent)
        let process = try #require(agent.process)
        let initialize = try #require(process.params(of: "initialize").first)
        #expect(initialize["protocolVersion"] as? Int == 1)
        let capabilities = try #require(initialize["clientCapabilities"] as? [String: Any])
        #expect((capabilities["fs"] as? [String: Any])?["readTextFile"] as? Bool == false)
        #expect((capabilities["fs"] as? [String: Any])?["writeTextFile"] as? Bool == false)
        #expect(capabilities["terminal"] as? Bool == false)
        #expect((initialize["clientInfo"] as? [String: Any])?["version"] as? String == "1.2.3")
        #expect(
            connection.info
                == LocalAgentInfo(canLoadSessions: true, canResumeSessions: true, canListSessions: true))
        #expect(agent.started == ["/Users/me/work"])
    }

    @Test func anAgentOfAnotherProtocolVersionIsEnded() async throws {
        var options = FakeACPAgent.Options()
        options.protocolVersion = 2
        let agent = FakeACPAgent(options: options)
        await #expect(throws: LocalAgentFailure.unsupportedProtocol(2)) { try await connect(agent) }
        let exit = await agent.process?.exited()
        #expect(exit?.status == 0)
    }

    @Test func aProgramThatDoesNotStartSaysSo() async throws {
        let agent = FakeACPAgent()
        agent.refuseStart()
        await #expect(throws: LocalAgentFailure.cannotStart(program: "Fake", reason: "refused by the test")) {
            try await connect(agent)
        }
    }

    @Test func aNewSessionGetsTheFolderAndOSMatesServerWithNoEnvironment() async throws {
        let agent = FakeACPAgent()
        let connection = try await connect(agent)
        let session = try await connection.newSession(in: "/Users/me/work", servers: [Self.server])
        #expect(session == LocalAgentSessionID("sess-1"))
        let params = try #require(agent.process?.params(of: "session/new").first)
        #expect(params["cwd"] as? String == "/Users/me/work")
        let servers = try #require(params["mcpServers"] as? [[String: Any]])
        #expect(servers.count == 1)
        #expect(servers[0]["name"] as? String == "osmates")
        #expect(servers[0]["command"] as? String == Self.server.command)
        #expect(servers[0]["args"] as? [String] == ["mcp", "--profile", "operator"])
        #expect((servers[0]["env"] as? [Any])?.isEmpty == true)
    }

    @Test func anAgentThatWantsItsSignInSaysSo() async throws {
        var options = FakeACPAgent.Options()
        options.newSessionError = (-32000, "Authentication required")
        let connection = try await connect(FakeACPAgent(options: options))
        await #expect(throws: LocalAgentFailure.needsSignIn) {
            try await connection.newSession(in: "/Users/me/work", servers: [])
        }
    }

    @Test func aPromptTurnStreamsMessagesPlansAndToolCallsThenEnds() async throws {
        let agent = FakeACPAgent { turn in
            turn.update(#"{"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "Thinking"}}"#)
            turn.update(
                #"{"sessionUpdate": "plan", "entries": [{"content": "Look", "priority": "high", "status": "in_progress"}]}"#
            )
            turn.update(
                #"{"sessionUpdate": "agent_message_chunk", "messageId": "m1", "content": {"type": "text", "text": "Hel"}}"#
            )
            turn.update(
                #"{"sessionUpdate": "agent_message_chunk", "messageId": "m1", "content": {"type": "text", "text": "lo"}}"#
            )
            turn.update(
                #"{"sessionUpdate": "tool_call", "toolCallId": "c1", "title": "Edit", "kind": "edit", "status": "pending", "rawInput": {"vm": "ubuntu"}}"#
            )
            turn.update(
                #"{"sessionUpdate": "tool_call_update", "toolCallId": "c1", "status": "completed", "content": [{"type": "diff", "path": "/w/a.txt", "oldText": "a\nb\n", "newText": "a\nc\n"}], "locations": [{"path": "/w/a.txt", "line": 2}]}"#
            )
            return "end_turn"
        }
        let connection = try await connect(agent)
        let events = Events(connection)
        let session = try await connection.newSession(in: "/w", servers: [])
        let reason = try await connection.prompt(
            LocalAgentPrompt(text: "Hi", links: [.init(name: "ubuntu", uri: "osmates://ubuntu/info")]), in: session)
        #expect(reason == .endTurn)
        try await events.waitFor { $0.count >= 6 }
        #expect(
            events.updates == [
                .thought("Thinking", message: nil),
                .plan([LocalAgentPlanEntry(content: "Look", priority: .high, status: .inProgress)]),
                .agentText("Hel", message: "m1"), .agentText("lo", message: "m1"),
                .toolCall(
                    LocalAgentToolCall(
                        id: "c1", title: "Edit", kind: .edit, status: .pending, input: #"{"vm":"ubuntu"}"#)),
                .toolCallUpdate(
                    .init(
                        id: "c1", status: .completed,
                        content: [.diff(LocalAgentDiff(path: "/w/a.txt", oldText: "a\nb\n", newText: "a\nc\n"))],
                        locations: [.init(path: "/w/a.txt", line: 2)])),
            ])
        let prompt = try #require(agent.process?.params(of: "session/prompt").first)
        #expect(prompt["sessionId"] as? String == "sess-1")
        let blocks = try #require(prompt["prompt"] as? [[String: Any]])
        #expect(blocks.count == 2)
        #expect(blocks[0]["type"] as? String == "text" && blocks[0]["text"] as? String == "Hi")
        #expect(
            blocks[1]["type"] as? String == "resource_link" && blocks[1]["uri"] as? String == "osmates://ubuntu/info")
    }

    @Test func aPermissionRequestWaitsForThePersonsChoice() async throws {
        let agent = FakeACPAgent { turn in
            let choice = await turn.ask(
                toolCall: #"{"toolCallId": "c1", "title": "Run ls", "kind": "execute"}"#,
                options:
                    #"[{"optionId": "yes", "name": "Allow", "kind": "allow_once"}, {"optionId": "no", "name": "Reject", "kind": "reject_once"}]"#
            )
            turn.update(#"{"sessionUpdate": "tool_call_update", "toolCallId": "c1", "status": "completed"}"#)
            return choice == "yes" ? "end_turn" : "refusal"
        }
        let connection = try await connect(agent)
        let events = Events(connection)
        let session = try await connection.newSession(in: "/w", servers: [])
        async let reason = connection.prompt(LocalAgentPrompt(text: "List"), in: session)
        try await events.waitFor { events in events.contains { if case .permission = $0 { true } else { false } } }
        let permission = try #require(events.permissions.first)
        #expect(permission.session == session)
        #expect(permission.toolCall == .init(id: "c1", title: "Run ls", kind: .execute))
        #expect(permission.options.map(\.kind) == [.allowOnce, .rejectOnce])
        #expect(permission.refusal?.id == "no")
        await connection.answer(permission.id, with: "yes")
        #expect(try await reason == .endTurn)
        let answer = try #require(agent.process?.responses.first)
        #expect(answer["id"] as? String == "question-1")
        let outcome = (answer["result"] as? [String: Any])?["outcome"] as? [String: Any]
        #expect(outcome?["outcome"] as? String == "selected" && outcome?["optionId"] as? String == "yes")
    }

    @Test func cancelEndsTheTurnAndAnswersOpenQuestionsWithCancelled() async throws {
        let agent = FakeACPAgent { turn in
            async let asked = turn.ask(
                toolCall: #"{"toolCallId": "c1", "title": "Delete", "kind": "delete"}"#,
                options: #"[{"optionId": "yes", "name": "Allow", "kind": "allow_once"}]"#)
            await turn.waitForCancel()
            _ = await asked
            return "cancelled"
        }
        let connection = try await connect(agent)
        let events = Events(connection)
        let session = try await connection.newSession(in: "/w", servers: [])
        async let reason = connection.prompt(LocalAgentPrompt(text: "Go"), in: session)
        try await events.waitFor { events in events.contains { if case .permission = $0 { true } else { false } } }
        let permission = try #require(events.permissions.first)
        await connection.cancel(session)
        #expect(try await reason == .cancelled)
        try await events.waitFor { $0.contains(.permissionWithdrawn(permission.id)) }
        let process = try #require(agent.process)
        #expect(process.methods.contains("session/cancel"))
        let outcome = (process.responses.first?["result"] as? [String: Any])?["outcome"] as? [String: Any]
        #expect(outcome?["outcome"] as? String == "cancelled")
    }

    @Test func aPromptWhileATurnRunsIsRefused() async throws {
        let agent = FakeACPAgent { turn in
            await turn.waitForCancel()
            return "cancelled"
        }
        let connection = try await connect(agent)
        let session = try await connection.newSession(in: "/w", servers: [])
        async let first = connection.prompt(LocalAgentPrompt(text: "One"), in: session)
        try await eventually { agent.process?.methods.contains("session/prompt") == true }
        await #expect(throws: LocalAgentFailure.busy) {
            try await connection.prompt(LocalAgentPrompt(text: "Two"), in: session)
        }
        await connection.cancel(session)
        #expect(try await first == .cancelled)
    }

    @Test func theAgentTakingAQuestionBackWithdrawsIt() async throws {
        // The person was asked: the agent takes the question back.
        let shown = Locked(false)
        let agent = FakeACPAgent { turn in
            async let asked = turn.ask(
                toolCall: #"{"toolCallId": "c1", "title": "Write", "kind": "edit"}"#,
                options: #"[{"optionId": "yes", "name": "Allow", "kind": "allow_once"}]"#)
            try? await eventually { shown.value }
            turn.process.withdraw("question-1")
            return await asked == nil ? "end_turn" : "refusal"
        }
        let connection = try await connect(agent)
        let events = Events(connection)
        let session = try await connection.newSession(in: "/w", servers: [])
        async let reason = connection.prompt(LocalAgentPrompt(text: "Go"), in: session)
        try await events.waitFor { events in events.contains { if case .permission = $0 { true } else { false } } }
        shown.withLock { $0 = true }
        #expect(try await reason == .endTurn)
        try await events.waitFor { events in
            events.contains { if case .permissionWithdrawn = $0 { true } else { false } }
        }
    }

    @Test func anAgentThatQuitsMidTurnFailsTheTurnAndEndsTheEvents() async throws {
        let agent = FakeACPAgent { turn in
            turn.update(#"{"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Working"}}"#)
            turn.process.exit(LocalAgentExit(status: 3, errors: "out of memory\n"))
            return "end_turn"
        }
        let connection = try await connect(agent)
        let events = Events(connection)
        let session = try await connection.newSession(in: "/w", servers: [])
        await #expect(throws: LocalAgentFailure.quit(LocalAgentExit(status: 3, errors: "out of memory\n"))) {
            try await connection.prompt(LocalAgentPrompt(text: "Go"), in: session)
        }
        try await events.waitFor {
            $0.last == LocalAgentEvent.exited(LocalAgentExit(status: 3, errors: "out of memory\n"))
        }
        await #expect(throws: LocalAgentFailure.self) { try await connection.newSession(in: "/w", servers: []) }
    }

    @Test func closingEndsTheAgentsInput() async throws {
        let agent = FakeACPAgent()
        let connection = try await connect(agent)
        let events = Events(connection)
        await connection.close()
        try await events.waitFor { $0.last == LocalAgentEvent.exited(LocalAgentExit(status: 0)) }
        #expect(agent.process?.wasTerminated == false)
    }

    @Test func theAgentsFileAndTerminalRequestsAreNotOffered() async throws {
        let agent = FakeACPAgent { turn in
            turn.process.write(
                #"{"jsonrpc": "2.0", "id": 9, "method": "fs/read_text_file", "params": {"sessionId": "sess-1", "path": "/etc/hosts"}}"#
            )
            try? await eventually { turn.process.responses.contains { $0["id"] as? Int == 9 } }
            return "end_turn"
        }
        let connection = try await connect(agent)
        let session = try await connection.newSession(in: "/w", servers: [])
        _ = try await connection.prompt(LocalAgentPrompt(text: "Read"), in: session)
        let refusal = try #require(agent.process?.responses.first { $0["id"] as? Int == 9 })
        #expect((refusal["error"] as? [String: Any])?["code"] as? Int == -32601)
    }

    @Test func linesThatAreNotJSONRPCAreSkipped() async throws {
        var options = FakeACPAgent.Options()
        options.noise = ["Starting agent…", "{\"not\": \"rpc\"}"]
        options.capabilities = #"{"loadSession": true}"#
        let connection = try await connect(FakeACPAgent(options: options))
        #expect(connection.info == LocalAgentInfo(canLoadSessions: true))
    }

    @Test func listedSessionsLoadWithTheirHistory() async throws {
        var options = FakeACPAgent.Options()
        options.capabilities = #"{"loadSession": true, "sessionCapabilities": {"list": {}}}"#
        options.listed =
            #"[{"sessionId": "old", "cwd": "/w", "title": "Fix the build", "updatedAt": "2026-11-12T10:00:00Z"}]"#
        options.history = [
            #"{"sessionUpdate": "user_message_chunk", "content": {"type": "text", "text": "Fix it"}}"#,
            #"{"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Done"}}"#,
        ]
        let connection = try await connect(FakeACPAgent(options: options))
        let events = Events(connection)
        let sessions = try await connection.sessions(in: "/w")
        #expect(sessions.map(\.id) == [LocalAgentSessionID("old")])
        #expect(sessions.first?.title == "Fix the build")
        #expect(sessions.first?.updated == Date(timeIntervalSince1970: 1_794_477_600))
        try await connection.load(LocalAgentSessionID("old"), in: "/w", servers: [])
        try await events.waitFor { $0.count == 2 }
        #expect(events.updates == [.userText("Fix it", message: nil), .agentText("Done", message: nil)])
        await #expect(throws: LocalAgentFailure.unsupported(method: "session/resume")) {
            try await connection.resume(LocalAgentSessionID("old"), in: "/w", servers: [])
        }
    }
}
