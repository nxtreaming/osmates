import CryptoKit
import Foundation
import OSMatesClients
import OSMatesDomain
import Testing

// Real MCP clients against a test-pattern machine; they call models, so only OSMATES_CONTRACT_CLIENTS run.
extension IntegrationTests {
    @Suite struct ClientContract {
        static let clients = Set(
            (IntegrationEnvironment.setting("OSMATES_CONTRACT_CLIENTS") ?? "").split(separator: ",").map(
                String.init))

        let environment = IntegrationEnvironment.current

        static func prompt(_ machine: String) -> String {
            """
            Use only the osmates MCP tools. Call screen_capture once for the virtual machine named \(machine), with \
            max_long_edge 1024 and format png. The image shows a dark blue background and one solid square. Reply \
            with one line and nothing else: COLOR=<the square's colour in one word>; X=<x of its top-left corner in \
            display pixels>; Y=<y of its top-left corner in display pixels>
            """
        }

        func startMachine(_ name: String, in environment: IntegrationEnvironment) async throws -> VirtualMachineSpec {
            let machine = try environment.makeMachine(named: name, display: DisplaySpec(width: 1024, height: 768))
            try environment.start(machine)
            _ = try #require(
                try await environment.waitForConsole(machine.spec, containing: "OSMATES-TEST-GUEST display"))
            return machine.spec
        }

        // The model's answer, as three values, within a few pixels.
        func check(_ answer: String) {
            let fields = Dictionary(
                answer.split(separator: ";").compactMap { field -> (String, String)? in
                    let parts = field.split(separator: "=", maxSplits: 1)
                    guard parts.count == 2 else { return nil }
                    return (
                        parts[0].trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
                        parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                }, uniquingKeysWith: { first, _ in first })
            #expect(fields["COLOR"]?.lowercased().contains("yellow") == true, "\(answer)")
            #expect(fields["X"].flatMap { Int($0) }.map { abs($0 - 200) <= 15 } == true, "\(answer)")
            #expect(fields["Y"].flatMap { Int($0) }.map { abs($0 - 100) <= 15 } == true, "\(answer)")
        }

        static func installed(_ name: String) -> URL? {
            (try? IntegrationEnvironment.run(URL(filePath: "/usr/bin/which"), [name])).map {
                URL(filePath: $0.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }

        static func installed(_ names: String...) -> Bool {
            names.allSatisfy { installed($0) != nil }
        }

        func program(_ name: String) throws -> URL {
            try #require(Self.installed(name), "\(name) is not on PATH")
        }

        // The person allows the client before its first call, by its program; a client a script runs in an interpreter is
        // the interpreter (ADR-0077).
        func allow(_ programs: [String], on machine: String, in environment: IntegrationEnvironment) throws {
            for name in programs {
                try environment.allowAgents(on: machine, scopes: [.observe], client: try program(name).path)
            }
        }

        var server: [String: Any] {
            get throws { ["command": try #require(environment).cli.path, "args": ["mcp"]] }
        }

        // A workspace whose configuration file, at a path relative to it, registers osmates.
        func workspace(_ name: String, configuration path: String, _ contents: [String: Any]) throws -> URL {
            let environment = try #require(environment)
            let workspace = environment.workDirectory.appending(path: name, directoryHint: .isDirectory)
            try? FileManager.default.removeItem(at: workspace)
            let file = workspace.appending(path: path)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: contents).write(to: file)
            return workspace
        }

        // The `result` text of a one-object JSON reply, which Claude Code and Cursor's agent print.
        func result(of output: String, key: String = "result") throws -> String {
            let reply = try #require(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
            return try #require(reply[key] as? String, "\(output)")
        }

        // An empty input, so a headless run never waits for one.
        @Test(
            .enabled(if: clients.contains("claude")), .enabled(if: installed("claude"), "claude is not on PATH"),
            .timeLimit(.minutes(10)))
        func claudeCodeSeesTheScreen() async throws {
            let environment = try #require(environment)
            let spec = try await startMachine("contract-claude", in: environment)
            defer { environment.stop(spec) }
            try allow(["claude"], on: spec.name, in: environment)

            let output = try IntegrationEnvironment.run(
                try program("claude"),
                [
                    "-p", Self.prompt(spec.name), "--mcp-config", try claudeConfiguration(), "--strict-mcp-config",
                    "--allowedTools", "mcp__osmates__screen_capture", "--output-format", "json",
                ], input: "")

            check(try result(of: output))
        }

        func claudeConfiguration(server custom: [String: Any]? = nil) throws -> String {
            let entry = try custom ?? server
            return String(
                decoding: try JSONSerialization.data(withJSONObject: ["mcpServers": ["osmates": entry]]), as: UTF8.self)
        }

        // osmates mcp behind two tees, which keep what the client sent and what the server answered.
        func teed(sending sent: URL, receiving received: URL) throws -> [String: Any] {
            [
                "command": "/bin/sh",
                "args": [
                    "-c", #"/usr/bin/tee -a "$0" | "$1" mcp | /usr/bin/tee -a "$2""#, sent.path,
                    try #require(environment).cli.path, received.path,
                ],
            ]
        }

        // A library Debian machine, whose agent runs vm_exec's programs.
        func libraryMachine(_ prefix: String, in environment: IntegrationEnvironment) throws -> String {
            let name = "\(prefix)-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates")
            do {
                try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            } catch {
                environment.remove(name)
                throw error
            }
            return name
        }

        static let taskArgv = ["sh", "-c", "sleep 20; cat /proc/sys/kernel/random/boot_id"]

        static func taskPrompt(_ machine: String) -> String {
            """
            Use only the osmates MCP tools. Call vm_exec once for the virtual machine named \(machine), with argv \
            ["sh", "-c", "sleep 20; cat /proc/sys/kernel/random/boot_id"]. It takes about 20 seconds: wait for its \
            result, then reply with one line and nothing else: BOOT=<the line it printed>
            """
        }

        // `claude -p` takes a task only reading stream-json with CLAUDE_AUTO_BACKGROUND_TASKS=1 (code.claude.com/docs/en/mcp).
        @Test(
            .enabled(if: clients.contains("claude")), .enabled(if: installed("claude"), "claude is not on PATH"),
            .timeLimit(.minutes(15)))
        func claudeCodeFollowsATaskToItsResult() async throws {
            let environment = try #require(environment)
            let claude = try program("claude")
            let name = try libraryMachine("contract-tasks", in: environment)
            defer { environment.remove(name) }
            try environment.allowAgents(on: name, scopes: [.observe, .execUser, .execAdmin], client: claude.path)
            let boot = try environment.guestOutput(name, "cat", "/proc/sys/kernel/random/boot_id")
            let sent = environment.workDirectory.appending(path: "\(name).requests")
            let received = environment.workDirectory.appending(path: "\(name).responses")
            defer {
                for file in [sent, received] { try? FileManager.default.removeItem(at: file) }
            }

            let run = try streamed(
                [
                    "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                    "--no-session-persistence", "--mcp-config",
                    try claudeConfiguration(server: teed(sending: sent, receiving: received)),
                    "--strict-mcp-config", "--allowedTools", "mcp__osmates__vm_exec",
                ],
                adding: ["CLAUDE_AUTO_BACKGROUND_TASKS": "1", "MCP_PROTOCOL_NEGOTIATION": "auto"],
                prompt: Self.taskPrompt(name), timeout: .seconds(600)
            ) { event in
                // The answer, not a turn that only says it waits for the task.
                event["type"] as? String == "result"
                    && (event["result"] as? String)?.contains(#/BOOT=[0-9a-f-]{36}/#) == true
            }

            #expect(run.status == 0 && !run.timedOut, "\(run.errors)")
            let uses = Self.uses(of: "mcp__osmates__vm_exec", in: run.events)
            #expect(uses.count == 1, "\(uses.map(\.input))")
            let use = try #require(uses.first)
            #expect(
                use.input["vm"] as? String == name && use.input["argv"] as? [String] == Self.taskArgv, "\(use.input)")
            let task = try #require(
                run.events.first {
                    Self.isSystem($0, "task_started") && $0["task_type"] as? String == "mcp_task"
                        && $0["tool_use_id"] as? String == use.id
                }?["task_id"] as? String, "no MCP task: \(run.events.compactMap { $0["subtype"] as? String })")
            #expect(
                run.events.contains {
                    Self.isSystem($0, "task_notification") && $0["task_id"] as? String == task
                        && $0["status"] as? String == "completed"
                })

            let requests = Self.events(in: try String(contentsOf: sent, encoding: .utf8))
            let responses = Self.events(in: try String(contentsOf: received, encoding: .utf8))
            let calls = requests.filter {
                $0["method"] as? String == "tools/call"
                    && ($0["params"] as? [String: Any])?["name"] as? String == "vm_exec"
            }
            #expect(calls.count == 1, "\(calls)")
            let call = try #require(calls.first)
            let job = try #require(
                (Self.response(to: call, in: responses)?["result"] as? [String: Any])?["taskId"] as? String,
                "vm_exec became no task: \(Self.response(to: call, in: responses) ?? [:])")
            let polls = requests.filter {
                $0["method"] as? String == "tasks/get" && ($0["params"] as? [String: Any])?["taskId"] as? String == job
            }
            let done = polls.compactMap { Self.response(to: $0, in: responses)?["result"] as? [String: Any] }
                .filter { $0["status"] as? String == "completed" }
            #expect(done.contains { Self.mentions($0["result"] ?? "", boot) }, "\(done)")
            let answer = try #require(run.events.last { $0["type"] as? String == "result" }?["result"] as? String)
            #expect(answer.contains("BOOT=\(boot)"), "\(answer)")
            let ran = try jobs(in: environment).first { $0["id"] as? String == job }
            #expect(
                ran?["machine"] as? String == name && ran?["kind"] as? String == "exec"
                    && ran?["state"] as? String == "succeeded", "\(ran ?? [:])")
        }

        static func codeModePrompt(_ machine: String) -> String {
            """
            Use only the osmates MCP tools, all from one piece of code. In it, call screen_capture for the virtual \
            machine named \(machine) with max_long_edge 1024 and format png, then call screen_wait for the same \
            machine with since_frame set to the frameId that screen_capture returned, until "stable", screenshot false \
            and timeout_seconds 10. Reply with one line and nothing else: FRAME=<the frameId screen_capture \
            returned>; WIDTH=<its displayWidth>; STABLE=<screen_wait's satisfied>
            """
        }

        // Claude Code gives a tool's structured content to the model as JSON text, and to Code Mode's script as that
        // text, so a script chains OSMates' calls although tools/list carries no outputSchema (ADR-0130). A result's
        // text past 50,000 characters would go to a file unless its tool set `anthropic/maxResultSizeChars`. Code Mode
        // runs only on Opus 5.5, Sonnet 5.5 and later, and otherwise starts with the ordinary tools, whatever model the
        // account defaults to (code.claude.com/docs/en/code-mode).
        @Test(
            .enabled(if: clients.contains("claude")), .enabled(if: installed("claude"), "claude is not on PATH"),
            .timeLimit(.minutes(10)))
        func claudeCodeChainsResultsInCodeMode() async throws {
            let environment = try #require(environment)
            let claude = try program("claude")
            let spec = try await startMachine("contract-claude-code", in: environment)
            defer { environment.stop(spec) }
            try allow(["claude"], on: spec.name, in: environment)
            let sent = environment.workDirectory.appending(path: "\(spec.name).requests")
            let received = environment.workDirectory.appending(path: "\(spec.name).responses")
            for file in [sent, received] { try? FileManager.default.removeItem(at: file) }
            defer {
                for file in [sent, received] { try? FileManager.default.removeItem(at: file) }
            }

            let ended = try IntegrationEnvironment.finished(
                claude,
                [
                    "-p", Self.codeModePrompt(spec.name), "--model", "claude-opus-5-5", "--settings",
                    #"{"env":{"CLAUDE_CODE_EXPERIMENTAL_CODE_MODE":"1"}}"#, "--mcp-config",
                    try claudeConfiguration(server: teed(sending: sent, receiving: received)), "--strict-mcp-config",
                    "--allowedTools", "REPL,mcp__osmates__screen_capture,mcp__osmates__screen_wait",
                    "--output-format", "stream-json", "--verbose", "--no-session-persistence",
                ], input: "", timeout: .seconds(420))

            #expect(ended.worked, "\(ended.errors)")
            let events = Self.events(in: ended.output)
            let uses = ["screen_capture", "screen_wait"].flatMap { Self.uses(of: "mcp__osmates__\($0)", in: events) }
            #expect(uses.count >= 2 && uses.allSatisfy { Self.isFromCode($0.id) }, "\(uses.map(\.id))")
            let requests = Self.events(in: try String(contentsOf: sent, encoding: .utf8))
            let responses = Self.events(in: try String(contentsOf: received, encoding: .utf8))
            // The frames the server answered with, by value: the script may capture more than once.
            let frames = Set(responses.compactMap { Self.structured($0)?["frameId"] as? String })
            #expect(!frames.isEmpty, "\(responses.map(Self.outline))")
            let waits = requests.filter {
                $0["method"] as? String == "tools/call"
                    && ($0["params"] as? [String: Any])?["name"] as? String == "screen_wait"
            }.compactMap { ($0["params"] as? [String: Any])?["arguments"] as? [String: Any] }
            #expect(waits.contains { frames.contains($0["since_frame"] as? String ?? "") }, "\(waits) \(frames)")
            let answer = try #require(
                events.last { $0["type"] as? String == "result" }?["result"] as? String, "\(ended.output)")
            #expect(frames.contains { answer.contains("FRAME=\($0)") } && answer.contains("WIDTH=1024"), "\(answer)")
            let largest = responses.map(Self.resultText(of:)).max() ?? 0
            #expect(largest < 50_000, "a result of \(largest) characters")
        }

        // Claude Code's ids for the calls a Code Mode script makes (code.claude.com/docs/en/code-mode).
        static func isFromCode(_ id: String) -> Bool {
            id.hasPrefix("toolu_cc_") || id.hasPrefix("repl_")
        }

        static func structured(_ response: [String: Any]?) -> [String: Any]? {
            (response?["result"] as? [String: Any])?["structuredContent"] as? [String: Any]
        }

        // A response without its images' data, for a failure's message.
        static func outline(_ response: [String: Any]) -> String {
            guard let result = response["result"] as? [String: Any] else { return "\(response)" }
            let content = ((result["content"] as? [[String: Any]]) ?? []).map {
                $0["type"] as? String == "text" ? "text: \($0["text"] ?? "")" : "\($0["type"] ?? "?")"
            }
            return "id \(response["id"] ?? "?"): \(content), structured: \(result["structuredContent"] ?? "none")"
        }

        // The characters of a result Claude Code keeps inline: its structured content as JSON, or its text.
        static func resultText(of response: [String: Any]?) -> Int {
            guard let result = response?["result"] as? [String: Any] else { return 0 }
            let text = ((result["content"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }
                .map(\.count).reduce(0, +)
            let structured =
                result["structuredContent"].flatMap { try? JSONSerialization.data(withJSONObject: $0) }
                .map { String(decoding: $0, as: UTF8.self).count } ?? 0
            return max(text, structured)
        }

        static func askingPrompt(_ machine: String) -> String {
            """
            Use only the osmates MCP tools. Call vm_exec once for the virtual machine named \(machine), with argv \
            ["true"]. If it fails, do not call it again: reply with its error text exactly and nothing else.
            """
        }

        // `claude -p` serves no elicitation, so the call fails naming `osmates agents allow` (ADR-0077 point 8).
        @Test(
            .enabled(if: clients.contains("claude")), .enabled(if: installed("claude"), "claude is not on PATH"),
            .timeLimit(.minutes(10)))
        func claudeCodePrintModeEndsAtAQuestion() async throws {
            let environment = try #require(environment)
            let claude = try program("claude")
            let spec = try await startMachine("contract-claude-ask", in: environment)
            defer { environment.stop(spec) }
            try allow(["claude"], on: spec.name, in: environment)
            let grants = try self.grants(in: environment)
            let before = Set(try jobs(in: environment).compactMap { $0["id"] as? String })

            let ended = try IntegrationEnvironment.finished(
                claude,
                [
                    "-p", Self.askingPrompt(spec.name), "--mcp-config", try claudeConfiguration(),
                    "--strict-mcp-config", "--tools", "", "--allowedTools", "mcp__osmates__vm_exec",
                    "--output-format", "stream-json", "--verbose", "--no-session-persistence",
                ], input: "", timeout: .seconds(300))

            #expect(ended.worked, "\(ended.errors)")
            let events = Self.events(in: ended.output)
            let refusals = Self.results(
                of: Set(Self.uses(of: "mcp__osmates__vm_exec", in: events).map(\.id)), in: events)
            #expect(!refusals.isEmpty, "\(ended.output)")
            for refusal in refusals {
                #expect(refusal.isError, "\(refusal.text)")
                #expect(refusal.text.contains("was not opened"), "\(refusal.text)")
                #expect(
                    refusal.text.contains("osmates agents allow ") && refusal.text.contains("--vm \(spec.id) --scope "),
                    "\(refusal.text)")
            }
            let answer = try #require(
                events.last { $0["type"] as? String == "result" }?["result"] as? String, "\(ended.output)")
            #expect(
                answer.contains("osmates agents allow ") && answer.contains("--vm \(spec.id) --scope "), "\(answer)")
            #expect(try self.grants(in: environment) == grants, "the run changed what clients may do")
            let ran = try jobs(in: environment).filter {
                !before.contains($0["id"] as? String ?? "") && $0["machine"] as? String == spec.name
            }
            #expect(ran.isEmpty, "\(ran)")
            #expect(
                try await environment.eventually { try questions(on: spec.name, in: environment).isEmpty },
                "a question on \(spec.name) outlived the run")
        }

        // Claude Code loads a server's skills only in an interactive session (ADR-0241), so `claude` runs in a terminal
        // of its own and opens /skills. Without the person's user settings it loads none of their plugins, the OSMates
        // plugin among them. It types nothing into a dialog, so no answer of the run becomes the person's setting.
        @Test(
            .enabled(if: clients.contains("claude")), .enabled(if: installed("claude"), "claude is not on PATH"),
            .timeLimit(.minutes(5)))
        func claudeCodeListsTheSkillInAnInteractiveSession() throws {
            let environment = try #require(environment)
            let claude = try program("claude")
            // Under the checkout, which the person trusts in Claude Code; a folder it does not trust asks first.
            let directory = environment.workDirectory.resolvingSymlinksInPath().appending(
                path: "contract-claude-skills", directoryHint: .isDirectory)
            let sent = environment.workDirectory.appending(path: "contract-claude-skills.requests")
            let received = environment.workDirectory.appending(path: "contract-claude-skills.responses")
            for file in [directory, sent, received] { try? FileManager.default.removeItem(at: file) }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer {
                for file in [directory, sent, received] { try? FileManager.default.removeItem(at: file) }
            }
            let settings = try claudeSettings()
            func exchanged() -> (requests: [[String: Any]], responses: [[String: Any]]) {
                (
                    Self.events(in: (try? String(contentsOf: sent, encoding: .utf8)) ?? ""),
                    Self.events(in: (try? String(contentsOf: received, encoding: .utf8)) ?? "")
                )
            }
            func answer(to method: String) -> [String: Any]? {
                let (requests, responses) = exchanged()
                return requests.first { $0["method"] as? String == method }.flatMap {
                    Self.response(to: $0, in: responses)?["result"] as? [String: Any]
                }
            }

            let session = try TerminalSession(
                claude,
                [
                    "--mcp-config", try claudeConfiguration(server: teed(sending: sent, receiving: received)),
                    "--strict-mcp-config", "--setting-sources", "project,local", "--no-chrome",
                ], in: directory)
            defer { session.end(within: .seconds(20)) }
            try #require(
                session.waitFor(.seconds(90)) { _ in answer(to: "skills/list") != nil },
                "Claude Code did not list the server's skills: \(session.text)")
            Thread.sleep(forTimeInterval: 2)
            try #require(!session.text.contains("Enter to confirm"), "Claude Code asks first: \(session.text)")
            session.type("/skills")
            Thread.sleep(forTimeInterval: 1)
            session.type("\r")

            #expect(session.waitFor(.seconds(30)) { $0.contains(#/osmates:osmates\s*mcp/#) }, "\(session.text)")
            session.type("\u{1B}")
            Thread.sleep(forTimeInterval: 1)
            session.type("/exit")
            Thread.sleep(forTimeInterval: 1)
            session.type("\r")
            #expect(session.end(within: .seconds(20)), "claude did not end at /exit")
            let extensions = (answer(to: "server/discover")?["capabilities"] as? [String: Any])?["extensions"]
            #expect(
                (extensions as? [String: Any])?["io.modelcontextprotocol/skills"] != nil,
                "\(exchanged().requests.compactMap { $0["method"] })")
            let skills = (answer(to: "skills/list")?["skills"] as? [[String: Any]]) ?? []
            #expect(skills.map { $0["uri"] as? String } == ["skill://osmates/SKILL.md"], "\(skills)")
            #expect(try claudeSettings() == settings, "the run changed what the person set in Claude Code")
        }

        // The person's Claude Code settings file, by SHA-256, and the choices its first-run dialogs keep in
        // .claude.json, such as Claude in Chrome's.
        func claudeSettings() throws -> [String: String] {
            let home = FileManager.default.homeDirectoryForCurrentUser
            let folder = IntegrationEnvironment.setting("CLAUDE_CONFIG_DIR").map { URL(filePath: $0) }
            let settings = (folder ?? home.appending(path: ".claude")).appending(path: "settings.json")
            var values: [String: String] = [:]
            if let data = try? Data(contentsOf: settings) {
                values["settings.json"] = "\(SHA256.hash(data: data))"
            }
            let state = try Data(contentsOf: (folder ?? home).appending(path: ".claude.json"))
            let keys = try #require(try JSONSerialization.jsonObject(with: state) as? [String: Any])
            for key in ["claudeInChromeDefaultEnabled", "theme", "autoUpdates"] {
                values[key] = keys[key].map { "\($0)" }
            }
            return values
        }

        // What a stream-json run printed, an event a line, and how it ended.
        struct Streamed {
            var events: [[String: Any]]
            var status: Int32
            var timedOut: Bool
            var errors: String
        }

        // A task needs the input open, so it stays open until `done` takes an event.
        func streamed(
            _ arguments: [String], adding variables: [String: String], prompt: String, timeout: Duration,
            until done: ([String: Any]) -> Bool
        ) throws -> Streamed {
            let environment = try #require(environment)
            let process = Process()
            process.executableURL = try program("claude")
            process.arguments = arguments
            var inherited = ProcessInfo.processInfo.environment
            inherited["CLAUDE_CODE_DISABLE_MCP_TASK_BACKGROUND"] = nil
            inherited["CLAUDE_CODE_MCP_AUTO_BACKGROUND_MS"] = nil
            process.environment = inherited.merging(variables) { _, new in new }
            let errorFile = environment.workDirectory.appending(path: "contract-claude-stream.err")
            try Data().write(to: errorFile)
            defer { try? FileManager.default.removeItem(at: errorFile) }
            let input = Pipe()
            let output = Pipe()
            let errors = try FileHandle(forWritingTo: errorFile)
            defer { try? errors.close() }
            process.standardInput = input
            process.standardOutput = output
            process.standardError = errors
            let started = ContinuousClock.now
            try process.run()
            let deadline = DispatchWorkItem { [process] in process.terminate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + Double(timeout.components.seconds), execute: deadline)
            defer { deadline.cancel() }
            let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": prompt]]
            input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: message) + Data("\n".utf8))

            var events: [[String: Any]] = []
            var buffer = Data()
            var open = true
            while true {
                let data = output.fileHandleForReading.availableData
                guard !data.isEmpty else { break }
                buffer.append(data)
                while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                    let line = Data(buffer[..<newline])
                    buffer = Data(buffer[(newline + 1)...])
                    guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                    events.append(event)
                    if open, done(event) {
                        try? input.fileHandleForWriting.close()
                        open = false
                    }
                }
            }
            if open {
                try? input.fileHandleForWriting.close()
            }
            process.waitUntilExit()
            let took = ContinuousClock.now - started
            return Streamed(
                events: events, status: process.terminationStatus,
                timedOut: process.terminationReason == .uncaughtSignal && took >= timeout,
                errors: (try? String(contentsOf: errorFile, encoding: .utf8)) ?? "")
        }

        static func events(in output: String) -> [[String: Any]] {
            output.split(whereSeparator: \.isNewline).compactMap {
                try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
            }
        }

        static func isSystem(_ event: [String: Any], _ subtype: String) -> Bool {
            event["type"] as? String == "system" && event["subtype"] as? String == subtype
        }

        static func blocks(of event: [String: Any]) -> [[String: Any]] {
            ((event["message"] as? [String: Any])?["content"] as? [[String: Any]]) ?? []
        }

        // The model's calls of `tool`.
        static func uses(of tool: String, in events: [[String: Any]]) -> [(id: String, input: [String: Any])] {
            events.filter { $0["type"] as? String == "assistant" }.flatMap(blocks(of:))
                .filter { $0["type"] as? String == "tool_use" && $0["name"] as? String == tool }
                .map { ($0["id"] as? String ?? "", $0["input"] as? [String: Any] ?? [:]) }
        }

        // A JSON-RPC response to `request`, from what the server sent.
        static func response(to request: [String: Any], in sent: [[String: Any]]) -> [String: Any]? {
            guard let id = request["id"] as? NSObject else { return nil }
            return sent.first { $0["method"] == nil && id.isEqual($0["id"]) }
        }

        static func mentions(_ value: Any, _ text: String) -> Bool {
            switch value {
            case let string as String: string.contains(text)
            case let values as [Any]: values.contains { mentions($0, text) }
            case let object as [String: Any]: object.values.contains { mentions($0, text) }
            default: false
            }
        }

        // What Claude Code gave the model back for those calls.
        static func results(of calls: Set<String>, in events: [[String: Any]]) -> [(isError: Bool, text: String)] {
            events.filter { $0["type"] as? String == "user" }.flatMap(blocks(of:))
                .filter { $0["type"] as? String == "tool_result" && calls.contains($0["tool_use_id"] as? String ?? "") }
                .map { block in
                    let text =
                        switch block["content"] {
                        case let text as String: text
                        case let parts as [[String: Any]]: parts.compactMap { $0["text"] as? String }.joined()
                        default: ""
                        }
                    return (block["is_error"] as? Bool ?? false, text)
                }
        }

        // The jobs osmatesd keeps, as the person lists them.
        func jobs(in environment: IntegrationEnvironment) throws -> [[String: Any]] {
            let output = try environment.run(environment.cli, "job", "list", "--json")
            return try #require(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [[String: Any]])
        }

        // What clients may do, as `osmates agents list` shows it, with each grant's scopes, a set, in one order.
        func grants(in environment: IntegrationEnvironment) throws -> [String] {
            let output = try environment.run(environment.cli, "agents", "list", "--json")
            let permissions = try #require(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
            return try ((permissions["grants"] as? [[String: Any]]) ?? []).map { grant in
                var grant = grant
                grant["scopes"] = (grant["scopes"] as? [String])?.sorted()
                return String(
                    decoding: try JSONSerialization.data(withJSONObject: grant, options: .sortedKeys), as: UTF8.self)
            }.sorted()
        }

        // The open questions about a machine, as `osmates agents list` shows them.
        func questions(on machine: String, in environment: IntegrationEnvironment) throws -> [[String: Any]] {
            let output = try environment.run(environment.cli, "agents", "list", "--json")
            let permissions = try #require(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
            return ((permissions["questions"] as? [[String: Any]]) ?? []).filter { Self.holds($0, machine) }
        }

        static func holds(_ value: Any, _ text: String) -> Bool {
            switch value {
            case let string as String: string == text
            case let values as [Any]: values.contains { holds($0, text) }
            case let object as [String: Any]: object.values.contains { holds($0, text) }
            default: false
            }
        }

        // Codex speaks 2025-06-18 unless mcp_connection_sharing is on (codex-rs/rmcp-client/src/protocol_mode.rs),
        // which 0.173.0 turned on by default; the installed pass takes its configuration as it is.
        enum CodexPass: String, CaseIterable, Sendable {
            case plain
            case connectionSharing = "connection-sharing"
            case installed

            var flags: [String] {
                switch self {
                case .plain: ["--disable", "mcp_connection_sharing"]
                case .connectionSharing: ["--enable", "mcp_connection_sharing"]
                case .installed: []
                }
            }

            func sharesConnections(version: [Int]) -> Bool {
                switch self {
                case .plain: false
                case .connectionSharing: true
                case .installed: !version.lexicographicallyPrecedes([0, 173])
                }
            }
        }

        // `codex-cli 0.175.0`, as numbers.
        func codexVersion() throws -> [Int] {
            let output = try IntegrationEnvironment.run(try program("codex"), ["--version"])
            let word = try #require(output.split(whereSeparator: \.isWhitespace).last, "\(output)")
            return word.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        }

        @Test(
            .enabled(if: clients.contains("codex")), .enabled(if: installed("codex"), "codex is not on PATH"),
            .timeLimit(.minutes(10)), arguments: CodexPass.allCases)
        func codexSeesTheScreen(_ pass: CodexPass) async throws {
            let environment = try #require(environment)
            let spec = try await startMachine("contract-codex-\(pass.rawValue)", in: environment)
            defer { environment.stop(spec) }
            try allow(["codex"], on: spec.name, in: environment)
            // Codex refuses to write its answer through a link, as a worktree's .cache can be.
            let answer = environment.workDirectory.resolvingSymlinksInPath().appending(path: "\(spec.name).txt")
            let sent = environment.workDirectory.appending(path: "\(spec.name).requests")
            try? FileManager.default.removeItem(at: sent)
            defer {
                for file in [answer, sent] { try? FileManager.default.removeItem(at: file) }
            }
            let launch = ["-c", "/usr/bin/tee -a \"$0\" | \"$1\" mcp", sent.path, environment.cli.path]

            try IntegrationEnvironment.run(
                try program("codex"),
                ["exec", "--skip-git-repo-check", "--sandbox", "read-only"] + pass.flags
                    + [
                        "-c", "mcp_servers.osmates.command=\"/bin/sh\"", "-c",
                        "mcp_servers.osmates.args=\(Self.toml(launch))",
                        "-o", answer.path, Self.prompt(spec.name),
                    ], input: "")

            check(try String(contentsOf: answer, encoding: .utf8))
            let requests = Self.events(in: try String(contentsOf: sent, encoding: .utf8))
            let first = requests.first
            let call = requests.first { $0["method"] as? String == "tools/call" }
            let version =
                ((call?["params"] as? [String: Any])?["_meta"] as? [String: Any])?[
                    "io.modelcontextprotocol/protocolVersion"] as? String
            if pass.sharesConnections(version: try codexVersion()) {
                #expect(first?["method"] as? String == "server/discover", "\(first ?? [:])")
                #expect(version == "2026-07-28", "\(call ?? [:])")
            } else {
                #expect(first?["method"] as? String == "initialize", "\(first ?? [:])")
                #expect((first?["params"] as? [String: Any])?["protocolVersion"] as? String == "2025-06-18")
                #expect(call != nil && version == nil, "\(call ?? [:])")
            }
        }

        // A TOML array of basic strings, as `codex -c` reads a value.
        static func toml(_ words: [String]) -> String {
            let quoted = words.map { "\"" + $0.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"") + "\"" }
            return "[" + quoted.joined(separator: ", ") + "]"
        }

        static func stopPrompt(_ machine: String) -> String {
            """
            Use only the osmates MCP tools. Call vm_stop once for the virtual machine named \(machine), with force \
            true. If it fails, do not call it again and do not try another way: reply with its error text exactly and \
            nothing else. If it works, reply with STOPPED and nothing else.
            """
        }

        // `codex exec` cancels a call that needs approval, as no one answers there: a tool annotated destructive or
        // open-world, such as vm_stop, reaches OSMates only once the server's tools are set to approve, and then
        // OSMates' own grant decides (codex-rs/core/src/mcp_tool_call.rs, 0.175.0).
        enum CodexApproval: String, CaseIterable, Sendable {
            case installed
            case approve

            var flags: [String] {
                switch self {
                case .installed: []
                case .approve: ["-c", "mcp_servers.osmates.default_tools_approval_mode=\"approve\""]
                }
            }
        }

        @Test(
            .enabled(if: clients.contains("codex")), .enabled(if: installed("codex"), "codex is not on PATH"),
            .timeLimit(.minutes(10)), arguments: CodexApproval.allCases)
        func codexExecRunsAToolThatChangesAMachine(_ approval: CodexApproval) async throws {
            let environment = try #require(environment)
            let spec = try await startMachine("contract-codex-\(approval.rawValue)", in: environment)
            defer { environment.stop(spec) }
            try environment.allowAgents(
                on: spec.name, scopes: [.observe, .lifecycle], client: try program("codex").path)
            let sent = environment.workDirectory.appending(path: "\(spec.name).requests")
            try? FileManager.default.removeItem(at: sent)
            defer { try? FileManager.default.removeItem(at: sent) }
            let launch = ["-c", "/usr/bin/tee -a \"$0\" | \"$1\" mcp", sent.path, environment.cli.path]

            let ended = try IntegrationEnvironment.finished(
                try program("codex"),
                ["exec", "--skip-git-repo-check", "--sandbox", "read-only", "--json"] + approval.flags
                    + [
                        "-c", "mcp_servers.osmates.command=\"/bin/sh\"", "-c",
                        "mcp_servers.osmates.args=\(Self.toml(launch))", Self.stopPrompt(spec.name),
                    ], input: "", timeout: .seconds(420))

            #expect(ended.worked, "\(ended.errors)")
            let items = Self.events(in: ended.output).filter { $0["type"] as? String == "item.completed" }
                .compactMap { $0["item"] as? [String: Any] }
            let calls = items.filter { $0["type"] as? String == "mcp_tool_call" && $0["tool"] as? String == "vm_stop" }
            #expect(calls.count == 1, "\(ended.output)")
            #expect(!items.contains { $0["type"] as? String == "command_execution" }, "\(ended.output)")
            let reached = Self.events(in: (try? String(contentsOf: sent, encoding: .utf8)) ?? "").filter {
                $0["method"] as? String == "tools/call"
                    && ($0["params"] as? [String: Any])?["name"] as? String == "vm_stop"
            }
            switch approval {
            case .installed:
                let error = (calls.first?["error"] as? [String: Any])?["message"] as? String ?? ""
                #expect(calls.first?["status"] as? String == "failed" && error.contains("approval"), "\(calls)")
                #expect(reached.isEmpty, "\(reached)")
                #expect(try environment.status(of: spec)?.state == .running)
            case .approve:
                #expect(calls.first?["status"] as? String == "completed", "\(calls)")
                #expect(reached.count == 1, "\(reached)")
                #expect(
                    try await environment.eventually(timeout: .seconds(60)) {
                        try environment.status(of: spec)?.state == .stopped
                    })
            }
        }

        // Gemini CLI, which shares its MCP client with Antigravity, reads the workspace's settings once trusted.
        @Test(
            .enabled(if: clients.contains("gemini")),
            .enabled(if: installed("gemini", "node"), "gemini or node is not on PATH"),
            .timeLimit(.minutes(10)))
        func geminiCLISeesTheScreen() async throws {
            let environment = try #require(environment)
            let spec = try await startMachine("contract-gemini", in: environment)
            defer { environment.stop(spec) }
            try allow(["gemini", "node"], on: spec.name, in: environment)
            let directory = try workspace(
                "contract-gemini", configuration: ".gemini/settings.json", ["mcpServers": ["osmates": server]])
            defer { try? FileManager.default.removeItem(at: directory) }

            let output = try IntegrationEnvironment.run(
                try program("gemini"),
                [
                    "--skip-trust", "--approval-mode", "yolo", "--allowed-mcp-server-names", "osmates",
                    "--output-format", "json", "-p", Self.prompt(spec.name),
                ], in: directory)

            check(try result(of: output, key: "response"))
        }

        @Test(
            .enabled(if: clients.contains("cursor")),
            .enabled(if: installed("cursor-agent", "node"), "cursor-agent or node is not on PATH"),
            .timeLimit(.minutes(10)))
        func cursorAgentSeesTheScreen() async throws {
            let environment = try #require(environment)
            let spec = try await startMachine("contract-cursor", in: environment)
            defer { environment.stop(spec) }
            try allow(["cursor-agent", "node"], on: spec.name, in: environment)
            let directory = try workspace(
                "contract-cursor", configuration: ".cursor/mcp.json", ["mcpServers": ["osmates": server]])
            defer { try? FileManager.default.removeItem(at: directory) }

            let output = try IntegrationEnvironment.run(
                try program("cursor-agent"),
                [
                    "-p", "--trust", "--approve-mcps", "--force", "--output-format", "json", "--workspace",
                    directory.path, Self.prompt(spec.name),
                ], in: directory)

            check(try result(of: output))
        }

        // Hermes otherwise borrows and refreshes Claude Code's and Codex's logins, whose refresh tokens are single-use.
        func hermesHome(_ name: String) throws -> URL {
            let environment = try #require(environment)
            let home = environment.workDirectory.appending(path: name, directoryHint: .isDirectory)
            try? FileManager.default.removeItem(at: home)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            var configuration = "auth:\n  adopt_external_logins: false\n"
            let settings = [
                ("default", "OSMATES_CONTRACT_HERMES_MODEL"), ("provider", "OSMATES_CONTRACT_HERMES_PROVIDER"),
            ]
            let model = settings.compactMap { key, name in
                IntegrationEnvironment.setting(name).map { value in
                    let escaped = value.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"")
                    return "  \(key): \"\(escaped)\"\n"
                }
            }
            if !model.isEmpty {
                configuration += "model:\n" + model.joined()
            }
            let file = home.appending(path: "config.yaml")
            try Data(configuration.utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return home
        }

        // Its own state folder keeps the home's gateway off the host lock of the person's Hermes.
        func inHermesHome(_ home: URL, _ program: String, _ arguments: [String]) throws
            -> IntegrationEnvironment.Finished
        {
            try IntegrationEnvironment.finished(
                URL(filePath: "/usr/bin/env"),
                ["HERMES_HOME=\(home.path)", "XDG_STATE_HOME=\(home.path)/state", program] + arguments, in: home)
        }

        // OSMates knows Hermes by the Python its launcher runs (hermes_cli/_launchers.py).
        func hermesPython() throws -> String {
            let launcher = try program("hermes")
            let text = try String(contentsOf: launcher, encoding: .utf8)
            let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            let shebang = try #require(lines.first.flatMap { $0.hasPrefix("#!") ? $0.dropFirst(2) : nil })
            let interpreter = firstWord(of: shebang.trimmingCharacters(in: .whitespaces))
            guard interpreter.hasSuffix("/sh") else { return interpreter }
            let exec = try #require(lines.first { $0.hasPrefix("exec ") })
            return firstWord(of: exec.dropFirst(5).trimmingCharacters(in: .whitespaces))
        }

        func firstWord(of text: String) -> String {
            guard let quote = text.first, quote == "\"" || quote == "'" else {
                return String(text.prefix { !$0.isWhitespace })
            }
            return String(text.dropFirst().prefix { $0 != quote })
        }

        // The SHA-256 and date of Claude Code's and Codex's credentials, which no Hermes run may read or refresh.
        func loginFiles() throws -> [String: String] {
            let home = FileManager.default.homeDirectoryForCurrentUser
            var files: [String: String] = [:]
            for path in [".codex/auth.json", ".claude/.credentials.json"] {
                let file = home.appending(path: path)
                guard FileManager.default.fileExists(atPath: file.path) else { continue }
                let modified = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
                files[path] = "\(SHA256.hash(data: try Data(contentsOf: file))) \(modified ?? .distantPast)"
            }
            return files
        }

        @Test(
            .enabled(if: clients.contains("hermes")), .enabled(if: installed("hermes"), "hermes is not on PATH"),
            .timeLimit(.minutes(10)))
        func hermesReadsTheEntry() throws {
            let environment = try #require(environment)
            let logins = try loginFiles()
            let home = try hermesHome("contract-hermes-entry")
            defer {
                try? FileManager.default.removeItem(at: home)
                #expect((try? loginFiles()) == logins)
            }
            let hermes = try program("hermes").path
            let osmates = environment.cli.path

            let install = try inHermesHome(home, osmates, ["mcp", "install", "hermes"])
            #expect(install.worked, "\(install.output)\(install.errors)")
            let test = try inHermesHome(home, hermes, ["mcp", "test", "osmates"])
            #expect(test.status == 0, "\(test.output)\(test.errors)")
            #expect(test.output.contains("screen_capture"), "\(test.output)")
            let again = try inHermesHome(home, osmates, ["mcp", "install", "hermes"])
            #expect(again.output.contains("already registered"), "\(again.output)\(again.errors)")
            let uninstall = try inHermesHome(home, osmates, ["mcp", "uninstall", "hermes"])
            #expect(uninstall.worked, "\(uninstall.output)\(uninstall.errors)")
            let gone = try inHermesHome(home, hermes, ["mcp", "test", "osmates"])
            #expect(gone.status == 3, "\(gone.output)\(gone.errors)")
        }

        // No `auth.json`: a refresh would spend the person's own token.
        @Test(
            .enabled(if: clients.contains("hermes")), .enabled(if: installed("hermes"), "hermes is not on PATH"),
            .timeLimit(.minutes(10)))
        func hermesSeesTheScreen() async throws {
            let environment = try #require(environment)
            let logins = try loginFiles()
            let spec = try await startMachine("contract-hermes", in: environment)
            defer { environment.stop(spec) }
            try environment.allowAgents(on: spec.name, scopes: [.observe], client: try hermesPython())
            let home = try hermesHome("contract-hermes")
            let hermes = try program("hermes").path
            defer {
                stopGateway(of: home, hermes: hermes)
                try? FileManager.default.removeItem(at: home)
                #expect((try? loginFiles()) == logins)
            }
            let install = try inHermesHome(home, environment.cli.path, ["mcp", "install", "hermes"])
            #expect(install.worked, "\(install.output)\(install.errors)")
            let registrar = ClientRegistrar(
                home: FileManager.default.homeDirectoryForCurrentUser, environment: ProcessInfo.processInfo.environment)
            let ownFile = try #require(registrar.client(withID: "hermes")?.configurationFiles.first)
            try FileManager.default.createSymbolicLink(
                at: home.appending(path: ".env"),
                withDestinationURL: ownFile.deletingLastPathComponent().appending(path: ".env"))

            let chat = try inHermesHome(
                home, hermes,
                [
                    "chat", "--oneshot", "--ignore-rules", "--toolsets", "mcp-osmates", "--format", "stream-json",
                    "-q", Self.prompt(spec.name),
                ])

            let events = chat.output.split(whereSeparator: \.isNewline).compactMap {
                try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
            }
            #expect(
                events.contains {
                    $0["type"] as? String == "tool_use" && $0["name"] as? String == "mcp__osmates__screen_capture"
                },
                "\(chat.output)\(chat.errors)")
            let result = try #require(events.last { $0["type"] as? String == "result" }, "\(chat.output)\(chat.errors)")
            check(try #require(result["text"] as? String))
        }

        func stopGateway(of home: URL, hermes: String) {
            let record = (try? Data(contentsOf: home.appending(path: "gateway.pid")))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            _ = try? inHermesHome(home, hermes, ["gateway", "stop", "--yes"])
            guard let pid = (record?["pid"] as? NSNumber)?.int32Value else { return }
            let deadline = ContinuousClock.now + .seconds(30)
            while kill(pid, 0) == 0 || errno != ESRCH, ContinuousClock.now < deadline {
                usleep(200_000)
            }
            #expect(kill(pid, 0) == -1 && errno == ESRCH, "the gateway \(pid) still runs")
        }
    }
}
