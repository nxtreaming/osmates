import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesMCP
import OSMatesTesting
import Synchronization
import Testing

// The names clients gave.
final class Reported: Sendable {
    let names = Mutex<[String]>([])
}

// The time AgentAccess reads, which a test moves past a question's lifetime.
final class Moment: Sendable {
    let date = Mutex(Date.now)
}

// osmates mcp in front of an agent's session: questions go to the person on the Mac, never answered in the client
// (ADR-0077 point 8).
struct GatedHarness {
    let client = Client()
    let server: MCPServer
    let access: AgentAccess
    let gate: AgentGate
    let supervisor: VirtualMachineSupervisor
    let jobs: JobQueue
    let reported = Reported()

    init(
        profile: AgentProfile = .full, questionLinks: ApprovalLinkForm = .appScheme,
        now: @escaping @Sendable () -> Date = { .now }
    ) async throws {
        let store = FakeMachineStore()
        let processes = FakeProcessMonitor()
        let identities = FakeCodeIdentity()
        let files = FakeHostFileSystem()
        let library = MachineLibrary.fake(store: store)
        access = AgentAccess(
            store: FakePermissionStore(), identities: identities, processes: processes,
            presenter: FakeApprovalPresenter(), files: files, library: library,
            commandLineIdentifier: FakeCodeIdentity.commandLineIdentifier,
            timing: AgentAccess.Timing(poll: .milliseconds(10)), now: now)
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: library,
            hostNetwork: FakeHostNetwork(), processes: processes,
            access: access, processIdentifier: 1, version: "1")
        let queue = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: files)
        jobs = queue
        processes.run(300, startedAt: Date(timeIntervalSince1970: 300), parent: 1)
        processes.run(500, startedAt: Date(timeIntervalSince1970: 500), parent: 300)
        identities.sign(
            try #require(processes.owner(300)),
            as: FakeCodeIdentity.team(
                "/usr/local/bin/claude", identifier: "com.anthropic.claude-code", team: "Q6L2SF6YDW",
                organization: "Anthropic PBC"))
        identities.sign(try #require(processes.owner(500)), as: FakeCodeIdentity.commandLine)
        let session = try await access.openSession(
            AgentSessionHello(processIdentifier: 500, kind: .mcp(profile: profile, reportedName: nil))
        ).session
        let gate = AgentGate(session: session, supervisor: supervisor, queue: queue, access: access, files: files)
        self.gate = gate
        _ = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let client = client
        let reported = reported
        server = MCPServer(
            toolbox: VirtualMachineToolbox(
                service: gate, jobs: gate, access: gate, recognizer: FakeTextRecognizer(), profile: profile,
                questionLinks: questionLinks, openFile: { _ in throw CancellationError() },
                openSource: { _ in throw CancellationError() }),
            name: "osmates", version: "1.0", instructions: "Test server.",
            clientName: { name in reported.names.withLock { $0.append(name) } }, send: { await client.send($0) })
    }

    static func meta(url: Bool, name: String = "Claude Code") -> JSONValue {
        [
            "io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientCapabilities": url ? ["elicitation": ["form": [:], "url": [:]]] : [:],
            "io.modelcontextprotocol/clientInfo": ["name": .string(name), "version": "1"],
        ]
    }

    func request(_ id: Int, _ method: String, _ params: JSONValue) async throws -> JSONValue {
        let message: JSONValue = [
            "jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method), "params": params,
        ]
        await client.asked(message)
        await server.receive(try JSONEncoder().encode(message))
        return try await client.response(to: id)
    }

    func call(_ id: Int, _ name: String, _ arguments: JSONValue, meta: JSONValue, extra: [String: JSONValue] = [:])
        async throws -> JSONValue
    {
        var params: [String: JSONValue] = ["name": .string(name), "arguments": arguments, "_meta": meta]
        params.merge(extra) { _, new in new }
        return try await request(id, "tools/call", .object(params))
    }

    func openQuestion() async throws -> ApprovalRequest {
        try #require(try await access.approvals(after: nil, waiting: .zero).first { $0.state == .pending })
    }
}

@Suite(.timeLimit(.minutes(1))) struct MCPApprovalTests {
    @Test func aPendingQuestionIsInputRequired() async throws {
        let harness = try await GatedHarness()

        let result = try #require(
            try await harness.call(1, "vm_info", ["vm": "dev"], meta: GatedHarness.meta(url: true))["result"])

        let question = try await harness.openQuestion()
        #expect(result["resultType"] == "input_required")
        #expect(result["requestState"] == .string(question.id.description))
        let input = try #require(result["inputRequests"]?["approval"])
        #expect(input["method"] == "elicitation/create")
        #expect(input["params"]?["mode"] == "url")
        #expect(input["params"]?["url"] == .string("osmates://approval/\(question.id)"))
        // A client may refuse a link that is not https, so its words say what works anyway.
        let message = try #require(input["params"]?["message"]?.stringValue)
        #expect(
            message.hasPrefix("OSMates on this Mac asks whether to use dev (observe). Switch to OSMates"), "\(message)")
        // The person's command names the machine by its identifier, never a name an agent may have chosen (ADR-0235).
        let dev = try await harness.supervisor.info(of: "dev").status.id
        #expect(message.hasSuffix("--vm \(dev) --scope observe --for 24h"), "\(message)")
    }

    // An app that claims osmates.com's links sends clients there, which macOS opens in it (ADR-0077 point 8).
    @Test func aClaimedLinkIsTheSitesAddress() async throws {
        let harness = try await GatedHarness(questionLinks: .web)

        let result = try #require(
            try await harness.call(1, "vm_info", ["vm": "dev"], meta: GatedHarness.meta(url: true))["result"])

        let question = try await harness.openQuestion()
        let input = try #require(result["inputRequests"]?["approval"])
        #expect(input["params"]?["url"] == .string("https://osmates.com/approval/\(question.id)"))
        #expect(result["requestState"] == .string(question.id.description))
    }

    @Test func refusesArgumentsBeforeAskingThePerson() async throws {
        let harness = try await GatedHarness()
        let least = ResourceLimits(of: try #require(MachineTemplate.named("debian-13")), host: .fake)
        let calls: [(String, JSONValue, String)] = [
            (
                "vm_create", ["name": "box", "cpus": 0],
                MachineRequestProblem(.cpuCount, .tooFewCPUs(minimum: least.cpuCounts.lowerBound)).description
            ),
            ("vm_create", ["name": "Box/1"], MachineRequestProblem(.name, .name(.separator)).description),
            (
                "vm_snapshot", ["vm": "dev", "name": "", "include_memory": true],
                SnapshotError.invalidName("").description
            ),
            (
                "vm_clone", ["source": "dev", "name": "Box/1"],
                MachineConfigurationError.invalidName("Box/1", .separator).description
            ),
        ]

        for (id, (tool, arguments, refusal)) in calls.enumerated() {
            let result = try #require(
                try await harness.call(id + 1, tool, arguments, meta: GatedHarness.meta(url: true))["result"])
            #expect(result["resultType"] == "complete" && result["isError"] == true, "\(tool)")
            #expect(result["content"]?.arrayValue?.first?["text"]?.stringValue == refusal)
        }
        #expect(try await harness.access.approvals(after: nil, waiting: .zero).isEmpty)
        #expect(try await harness.jobs.jobs().isEmpty)
    }

    @Test func refusesGuestArgumentsBeforeAskingThePerson() async throws {
        let harness = try await GatedHarness()
        let dev = try #require(try await harness.supervisor.info(of: "dev").configuration)
        _ = try await harness.supervisor.startMachine(named: "dev")
        _ = try await harness.supervisor.checkIn(dev.id, worker: 7, control: FakeMachineControl())
        try await harness.supervisor.report(.running, detail: nil, for: dev.id)
        let relative = GuestRequestError.relativePath("a.txt").description
        let text = String(repeating: "a", count: ClipboardLimits.maximumText + 1)
        let calls: [(String, JSONValue, String)] = [
            ("vm_exec", ["vm": "dev", "argv": ["true"], "user": ""], GuestRequestError.emptyUser.description),
            (
                "vm_run",
                ["source": "dev", "argv": ["true"], "copy_in": [["host_path": "/tmp/a", "guest_path": "a.txt"]]],
                relative
            ),
            (
                "vm_run",
                ["source": "dev", "argv": ["true"], "workspace": ["host_path": "/tmp/w", "guest_path": "w"]],
                WorkspaceError.invalidGuestPath("w").description
            ),
            (
                "vm_workspace_push", ["vm": "dev", "host_path": "/tmp/w", "guest_path": "w"],
                WorkspaceError.invalidGuestPath("w").description
            ),
            ("vm_push", ["vm": "dev", "host_path": "/tmp/a", "guest_path": "a.txt"], relative),
            ("vm_pull", ["vm": "dev", "guest_path": "a.txt", "host_path": "/tmp/a"], relative),
            ("vm_read_file", ["vm": "dev", "path": "a.txt"], relative),
            ("vm_write_file", ["vm": "dev", "path": "a.txt", "content": "a"], relative),
            (
                "vm_write_clipboard", ["vm": "dev", "text": .string(text)],
                ClipboardError.textTooLarge(bytes: text.utf8.count).description
            ),
            (
                "vm_forward", ["vm": "dev", "add": ["8080:80", "8080:81"]],
                PortForwardError.namedTwice(PortForward.Key(hostPort: 8080)).description
            ),
            ("vm_logs", ["vm": "dev", "max_bytes": 0], "max_bytes must be between 1 and 32768."),
        ]

        for (id, (tool, arguments, refusal)) in calls.enumerated() {
            let result = try #require(
                try await harness.call(id + 1, tool, arguments, meta: GatedHarness.meta(url: true))["result"])
            #expect(result["content"]?.arrayValue?.first?["text"]?.stringValue == refusal, "\(tool)")
        }
        #expect(try await harness.access.approvals(after: nil, waiting: .zero).isEmpty)
        #expect(try await harness.jobs.jobs().isEmpty)
    }

    @Test func noURLElicitationWithoutTheCapability() async throws {
        let harness = try await GatedHarness()

        let response = try await harness.call(
            1, "vm_start", ["name": "dev", "wait_seconds": 0], meta: GatedHarness.meta(url: false))

        let result = try #require(response["result"])
        #expect(result["resultType"] == "complete" && result["isError"] == true)
        #expect(result["inputRequests"] == nil)
        let text = try #require(result["content"]?.arrayValue?.first?["text"]?.stringValue)
        #expect(text.contains("asking the person on the Mac"))
        let dev = try await harness.supervisor.info(of: "dev").status.id
        #expect(
            text.hasSuffix(
                "Or the person allows you ahead by running this themselves on the Mac: osmates agents allow "
                    + #"'identifier "com.anthropic.claude-code" and anchor apple generic and certificate "#
                    + #"leaf[subject.OU] = Q6L2SF6YDW' --vm "# + "\(dev) --scope lifecycle --for 24h"), "\(text)")
        #expect(result["structuredContent"]?["error"]?["code"] == "approvalPending")
        #expect(result["structuredContent"]?["error"]?["kind"] == "temporary")
    }

    // The retry after the person's answer, or after nobody's, fails with its code and kind (ADR-0130).
    @Test(arguments: [true, false]) func aRefusedOrExpiredQuestionFailsWithItsCode(_ refused: Bool) async throws {
        let moment = Moment()
        let harness = try await GatedHarness(now: { moment.date.withLock { $0 } })
        let first = try #require(
            try await harness.call(1, "vm_info", ["vm": "dev"], meta: GatedHarness.meta(url: true))["result"])
        let state = try #require(first["requestState"])
        let question = try await harness.openQuestion()
        if refused {
            try await harness.access.answer(question.id, with: .deny)
        } else {
            moment.date.withLock { $0 += ApprovalRequest.lifetime + 1 }
        }

        let retried = try #require(
            try await harness.call(
                2, "vm_info", ["vm": "dev"], meta: GatedHarness.meta(url: true),
                extra: ["requestState": state, "inputResponses": ["approval": ["action": "accept"]]])["result"])

        #expect(retried["resultType"] == "complete" && retried["isError"] == true)
        let error = try #require(retried["structuredContent"]?["error"])
        #expect(error["code"] == (refused ? "approvalRefused" : "approvalExpired"), "\(error)")
        #expect(error["kind"] == (refused ? "failed" : "temporary"), "\(error)")
    }

    @Test func theRetryEchoesStateAndWaits() async throws {
        let harness = try await GatedHarness()
        let first = try #require(
            try await harness.call(1, "vm_info", ["vm": "dev"], meta: GatedHarness.meta(url: true))["result"])
        let state = try #require(first["requestState"])
        let question = try await harness.openQuestion()
        let access = harness.access
        let answer = Task {
            try await Task.sleep(for: .milliseconds(100))
            try await access.answer(question.id, with: .allow(duration: .day, scopes: [.observe]))
        }

        let retried = try #require(
            try await harness.call(
                2, "vm_info", ["vm": "dev"], meta: GatedHarness.meta(url: true),
                extra: ["requestState": state, "inputResponses": ["approval": ["action": "accept"]]])["result"])

        try await answer.value
        #expect(retried["resultType"] == "complete" && retried["isError"] == nil)
        #expect(retried["content"]?.arrayValue?.first?["text"]?.stringValue?.hasPrefix("dev (") == true)
    }

    @Test(arguments: ["decline", "cancel"]) func aDeclinedOrCancelledLinkLeavesTheQuestionOpen(_ action: String)
        async throws
    {
        let harness = try await GatedHarness()
        let first = try #require(
            try await harness.call(1, "vm_info", ["vm": "dev"], meta: GatedHarness.meta(url: true))["result"])

        let state = try #require(first["requestState"])
        let retried = try #require(
            try await harness.call(
                2, "vm_info", ["vm": "dev"], meta: GatedHarness.meta(url: true),
                extra: ["requestState": state, "inputResponses": ["approval": ["action": .string(action)]]])["result"])

        #expect(retried["isError"] == true)
        let text = try #require(retried["content"]?.arrayValue?.first?["text"]?.stringValue)
        #expect(text.contains("was not opened"))
        // Claude Code 2.1.319 cancels the link in `claude -p`, so the person's command comes with the refusal.
        let dev = try await harness.supervisor.info(of: "dev").status.id
        #expect(
            text.hasSuffix(
                "Or the person allows you ahead by running this themselves on the Mac: osmates agents allow "
                    + #"'identifier "com.anthropic.claude-code" and anchor apple generic and certificate "#
                    + #"leaf[subject.OU] = Q6L2SF6YDW' --vm "# + "\(dev) --scope observe --for 24h"), "\(text)")
        #expect(try await harness.openQuestion().state == .pending)
    }

    // The person answered before the client's decline came: the call goes ahead.
    @Test func aDeclineAfterTheAnswerRunsTheCall() async throws {
        let harness = try await GatedHarness()
        let first = try #require(
            try await harness.call(1, "vm_info", ["vm": "dev"], meta: GatedHarness.meta(url: true))["result"])
        let state = try #require(first["requestState"])
        let question = try await harness.openQuestion()
        try await harness.access.answer(question.id, with: .allow(duration: .day, scopes: [.observe]))

        let retried = try #require(
            try await harness.call(
                2, "vm_info", ["vm": "dev"], meta: GatedHarness.meta(url: true),
                extra: ["requestState": state, "inputResponses": ["approval": ["action": "cancel"]]])["result"])

        #expect(retried["isError"] == nil)
        #expect(retried["content"]?.arrayValue?.first?["text"]?.stringValue?.hasPrefix("dev (") == true)
    }

    @Test func legacyGetsURLElicitationRequiredAndCompletion() async throws {
        let harness = try await GatedHarness()
        _ = try await harness.request(
            1, "initialize",
            [
                "protocolVersion": "2025-11-25", "capabilities": ["elicitation": ["url": [:]]],
                "clientInfo": ["name": "Codex"],
            ])

        let response = try await harness.request(2, "tools/call", ["name": "vm_info", "arguments": ["vm": "dev"]])

        #expect(response["error"]?["code"] == -32042)
        let elicitation = try #require(response["error"]?["data"]?["elicitations"]?.arrayValue?.first)
        let question = try await harness.openQuestion()
        #expect(elicitation["mode"] == "url" && elicitation["elicitationId"] == .string(question.id.description))
        #expect(elicitation["url"] == .string(question.id.url.absoluteString))

        try await harness.access.answer(question.id, with: .allow(duration: .session, scopes: [.observe]))
        try await eventually(every: .milliseconds(10)) {
            await !harness.client.notifications("notifications/elicitation/complete").isEmpty
        }
        let complete = await harness.client.notifications("notifications/elicitation/complete")
        #expect(complete.first?["params"]?["elicitationId"] == .string(question.id.description))
    }

    @Test func otherClientsGetText() async throws {
        let harness = try await GatedHarness()
        _ = try await harness.request(
            1, "initialize", ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "Gemini"]])

        let response = try await harness.request(
            2, "tools/call", ["name": "vm_start", "arguments": ["name": "dev", "wait_seconds": 0]])

        #expect(response["error"] == nil)
        #expect(
            response["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue?.contains("question apr-") == true)
    }

    @Test func readsLegacyCapabilitiesFromInitialize() async throws {
        let harness = try await GatedHarness()
        _ = try await harness.request(
            1, "initialize", ["protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": ["name": "x"]])

        let response = try await harness.request(
            2, "tools/call", ["name": "vm_start", "arguments": ["name": "dev", "wait_seconds": 0]])

        #expect(response["error"] == nil, "no URL elicitation for a client that did not declare it")
    }

    @Test func capturesClientInfo() async throws {
        let harness = try await GatedHarness()
        _ = try await harness.request(
            1, "initialize", ["protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": ["name": "Codex"]])
        _ = try await harness.call(2, "vm_list", [:], meta: GatedHarness.meta(url: false, name: "Claude Code"))

        #expect(harness.reported.names.withLock { $0 } == ["Codex", "Claude Code"])
    }

    @Test func controlAcquireAndRelease() async throws {
        let harness = try await GatedHarness()
        _ = try await PersonAccess(harness.access, machines: harness.supervisor).grant(
            GrantRequest(client: "claude-code", target: .machine("dev"), scopes: [.input], duration: .day))

        let acquired = try #require(
            try await harness.call(
                1, "control_acquire", ["vm": "dev", "minutes": 5], meta: GatedHarness.meta(url: false))[
                    "result"])
        #expect(acquired["isError"] == nil)
        #expect(try await harness.supervisor.info(of: "dev").control?.length == 5)

        let released = try #require(
            try await harness.call(2, "control_release", ["vm": "dev"], meta: GatedHarness.meta(url: false))["result"])
        #expect(released["isError"] == nil && released["structuredContent"] == ["vm": "dev"])
        #expect(try await harness.supervisor.info(of: "dev").control == nil)
    }

    // osmatesd makes the session's process the owner of a clone bound to it (ADR-0143).
    @Test func aBoundCloneBelongsToThisSession() async throws {
        let harness = try await GatedHarness()
        let person = PersonAccess(harness.access, machines: harness.supervisor)
        _ = try await person.grant(
            GrantRequest(client: "claude-code", target: .newMachines, scopes: [.lifecycle], duration: .day))
        _ = try await person.grant(
            GrantRequest(client: "claude-code", target: .machine("dev"), scopes: [.lifecycle], duration: .day))

        let result = try #require(
            try await harness.call(
                1, "vm_clone", ["source": "dev", "name": "scratch", "ephemeral": true, "bind_to_session": true],
                meta: GatedHarness.meta(url: false))["result"])

        #expect(result["isError"] == nil, "\(result)")
        #expect(result["structuredContent"]?["owner"]?["processIdentifier"] == 500)
        #expect(
            result["content"]?.arrayValue?.first?["text"]?.stringValue?.contains("It stops when this session ends.")
                == true)
    }

    @Test func listShowsThisClientsAccess() async throws {
        let harness = try await GatedHarness()

        let result = try #require(
            try await harness.call(
                1, "vm_list", ["include_stopped": true], meta: GatedHarness.meta(url: false))["result"])

        let text = try #require(result["content"]?.arrayValue?.first?["text"]?.stringValue)
        #expect(text.contains("dev (") && text.contains("you may: no access yet"))
    }

    @Test func rendersEachDenialWithItsNextStep() {
        let ticket = ApprovalTicket(id: ApprovalID(), summary: "use dev (input)", expiresAt: .now)
        let texts = [
            ServiceError.approvalPending(ticket).description,
            ServiceError.approvalRefused("use dev (input)", until: .now).description,
            ServiceError.approvalExpired("use dev (input)").description,
            ServiceError.controlHeld(by: "“codex”", until: .now).description,
            ServiceError.controlPausedByPerson(machine: "dev", since: .now, interruptedInput: false).description,
            ServiceError.notPermitted(PermissionDenial(operation: "typing into dev", reason: .profile(.readOnly)))
                .description,
            ServiceError.notPermitted(PermissionDenial(operation: "Setting a password", reason: .personOnly))
                .description,
        ]
        #expect(texts[0].contains("switch to OSMates") && texts[0].contains("call again with the same arguments"))
        #expect(texts[1].localizedCaseInsensitiveContains("ask the person"))
        #expect(texts[2].contains("Call again"))
        #expect(texts[3].contains("control_acquire"))
        #expect(texts[4].contains("until they choose Resume Agent"))
        #expect(texts[5].contains("profile, read-only,") && texts[5].contains("sets each agent's profile in OSMates"))
        #expect(texts[6].contains("for the person only"))
    }

    @Test func profilesFilterByOperationKinds() async throws {
        let harness = try await GatedHarness(profile: .operator)
        let tools = try #require(
            try await harness.request(1, "tools/list", ["_meta": GatedHarness.meta(url: false)])["result"]?["tools"]?
                .arrayValue)
        let names = Set(tools.compactMap { $0["name"]?.stringValue })
        #expect(names.contains("control_acquire") && names.contains("vm_exec"))
        #expect(!names.contains("vm_create") && !names.contains("vm_delete"))
    }
}
