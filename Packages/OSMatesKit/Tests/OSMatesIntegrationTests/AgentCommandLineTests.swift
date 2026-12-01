import Darwin
import Foundation
import OSMatesDomain
import OSMatesPlatform
import Testing

// `osmates agent` as an agent runs it: the test runner is the program above every command, so the commands of a run
// share its session, as an MCP session of `osmates mcp` it starts is another of the same client (ADR-0143). Each
// machine is made for its test and deleted after it, one at a time.
extension IntegrationTests {
    @Suite(.serialized) struct AgentCommandLine {
        let environment = IntegrationEnvironment.current

        // Use a running clone so the Windows base stays unchanged.
        static let windows = IntegrationEnvironment.setting("OSMATES_AGENT_CLI_WINDOWS")

        static var imageFolder: String {
            AgentRun.home.appending(path: "Library/Caches/com.osmates.OSMates/agent").path(percentEncoded: false)
        }

        // A library Debian machine with a screen, running with its agent.
        func machine(_ prefix: String, in environment: IntegrationEnvironment) throws -> String {
            let name = "\(prefix)-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates",
                "--display", "1280x800")
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            return name
        }

        func agent(_ arguments: String..., input: String? = nil) throws -> IntegrationEnvironment.Finished {
            try agent(arguments, input: input)
        }

        func agent(_ arguments: [String], input: String? = nil) throws -> IntegrationEnvironment.Finished {
            let environment = try #require(environment)
            return try IntegrationEnvironment.finished(environment.cli, ["agent"] + arguments, input: input)
        }

        static func object(_ text: String?) -> [String: Any] {
            guard let text, let data = text.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return [:] }
            return object
        }

        static func output(_ ended: IntegrationEnvironment.Finished) -> [String: Any] {
            object(ended.output.split(whereSeparator: \.isNewline).last.map(String.init))
        }

        // MCP's error object, standard error's last line.
        static func error(_ ended: IntegrationEnvironment.Finished) -> [String: Any] {
            object(ended.errors.split(whereSeparator: \.isNewline).last.map(String.init))["error"] as? [String: Any]
                ?? [:]
        }

        static func images(_ ended: IntegrationEnvironment.Finished) -> [String] {
            ended.errors.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("image: ") }.map {
                String($0.dropFirst("image: ".count))
            }
        }

        // What an MCP result and a command's --json share: the same keys, and the same values of the fields that say
        // what happened rather than when.
        static let stable = [
            "vm", "coordinateSpace", "method", "outcome", "performed", "width", "height",
        ]

        // Whether a live screen settled depends on the moment each side waited: the same JSON type, not the same value.
        static let momentary = ["satisfied"]

        static func jsonType(_ value: Any?) -> String {
            guard let value else { return "none" }
            if CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() { return "boolean" }
            return switch value {
            case is NSNumber: "number"
            case is String: "string"
            case is [Any]: "array"
            case is [String: Any]: "object"
            default: "\(type(of: value))"
            }
        }

        func expectSame(
            _ command: IntegrationEnvironment.Finished, _ mcp: [String: Any], _ what: String,
            sourceLocation: SourceLocation = #_sourceLocation
        ) {
            let failed = mcp["isError"] as? Bool == true
            #expect(command.worked == !failed, "\(what): \(command.errors)", sourceLocation: sourceLocation)
            guard command.worked, let structured = mcp["structuredContent"] as? [String: Any] else { return }
            let printed = Self.output(command)
            #expect(Set(printed.keys) == Set(structured.keys), "\(what)", sourceLocation: sourceLocation)
            for key in Self.stable where structured[key] != nil {
                #expect(
                    "\(printed[key] ?? "none")" == "\(structured[key] ?? "none")", "\(what): \(key)",
                    sourceLocation: sourceLocation)
            }
            for key in Self.momentary where structured[key] != nil {
                #expect(
                    Self.jsonType(printed[key]) == Self.jsonType(structured[key]), "\(what): \(key)",
                    sourceLocation: sourceLocation)
            }
        }

        // One session drives a machine at a time: each side gives the lease back before the other's call. A side that
        // holds none is refused, which changes nothing.
        func giveBack(_ name: String, _ session: MCPSession? = nil) throws {
            if let session {
                _ = try session.call("control_release", ["vm": name])
            } else {
                _ = try agent("call", "control_release", #"{"vm": "\#(name)"}"#)
            }
        }

        func expectImagesSaved(
            _ ended: IntegrationEnvironment.Finished, sourceLocation: SourceLocation = #_sourceLocation
        ) {
            for path in Self.images(ended) {
                var status = stat()
                #expect(path.hasPrefix(Self.imageFolder + "/"), "\(path)", sourceLocation: sourceLocation)
                #expect(lstat(path, &status) == 0, "\(path)", sourceLocation: sourceLocation)
                #expect(
                    status.st_mode & S_IFMT == S_IFREG && status.st_mode & 0o777 == 0o600,
                    sourceLocation: sourceLocation)
            }
        }

        @Test(.timeLimit(.minutes(20))) func everyCommandPrintsWhatItsToolReturns() async throws {
            let environment = try #require(environment)
            let name = try machine("agcli-tools", in: environment)
            defer { environment.remove(name) }
            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }

            let shot = try agent("screenshot", name, "--max-long-edge", "640", "--json")
            #expect(shot.worked && Self.images(shot).count == 1, "\(shot.errors)")
            expectImagesSaved(shot)
            let frame = try #require(Self.output(shot)["frameId"] as? String)
            #expect(Self.output(shot)["width"] as? Int == 640)
            let rows: [([String], String, [String: Any])] = [
                (
                    ["wait", name, "--until", "stable", "--timeout-seconds", "5"], "screen_wait",
                    ["vm": name, "until": "stable", "timeout_seconds": 5, "screenshot": false]
                ),
                (["text", name, "--min-confidence", "0.5"], "screen_text", ["vm": name, "min_confidence": 0.5]),
                (
                    ["move", name, "200", "150", "--frame-id", frame], "input_actions",
                    ["vm": name, "actions": [["action": "mouse_move", "coordinate": [200, 150]]], "frame_id": frame]
                ),
                (
                    ["click", name, "200", "150"], "input_actions",
                    ["vm": name, "actions": [["action": "click", "coordinate": [200, 150]]]]
                ),
                (
                    ["scroll", name, "200", "150", "--dy", "1"], "input_actions",
                    [
                        "vm": name,
                        "actions": [["action": "scroll", "coordinate": [200, 150], "scroll_x": 0, "scroll_y": 100]],
                    ]
                ),
                (
                    ["drag", name, "100", "100", "140", "120"], "input_actions",
                    [
                        "vm": name,
                        "actions": [
                            ["action": "left_click_drag", "path": [["x": 100, "y": 100], ["x": 140, "y": 120]]]
                        ],
                    ]
                ),
                (
                    ["key", name, "shift", "--repeating", "2"], "input_actions",
                    ["vm": name, "actions": [["action": "key", "text": "shift", "repeat": 2]]]
                ),
                (
                    ["actions", name, #"[{"action": "wait", "duration": 0}]"#], "input_actions",
                    ["vm": name, "actions": [["action": "wait", "duration": 0]]]
                ),
                (
                    ["type", name, "osmates", "--method", "keys"], "type_text",
                    ["vm": name, "text": "osmates", "method": "keys"]
                ),
                (
                    ["clipboard", "write", name, "--text", "Agent text"], "vm_write_clipboard",
                    ["vm": name, "text": "Agent text"]
                ),
                (["clipboard", "read", name, "--part", "text"], "vm_read_clipboard", ["vm": name, "part": "text"]),
                (["resize", name, "1024x768"], "vm_resize", ["vm": name, "width": 1024, "height": 768]),
                (["resize", name, "1280x800"], "vm_resize", ["vm": name, "width": 1280, "height": 800]),
                (["sign-in", name], "vm_sign_in", ["vm": name]),
            ]
            for (words, tool, arguments) in rows {
                let command = try agent(words + ["--json"])
                try giveBack(name)
                let served = try session.call(tool, arguments)
                try giveBack(name, session)
                expectSame(command, served, words.joined(separator: " "))
                expectImagesSaved(command)
            }
            let waited = try agent("wait", name, "--until", "stable", "--screenshot", "--json")
            #expect(Self.images(waited).count == 1 && Self.output(waited)["screenshot"] != nil, "\(waited.errors)")
            let called = try agent("call", "vm_info", "-", "--json", input: #"{"vm": "\#(name)"}"#)
            expectSame(called, try session.call("vm_info", ["vm": name]), "call vm_info")
            let tools = try agent("tools")
            #expect(tools.worked && tools.output.contains("screen_capture"))
        }

        @Test(.timeLimit(.minutes(20))) func refusalsAndTheLeaseFollowTheSession() async throws {
            let environment = try #require(environment)
            let name = try machine("agcli-lease", in: environment)
            defer { environment.remove(name) }
            let runner = IntegrationEnvironment.runner
            defer { _ = try? environment.run(environment.cli, "agents", "profile", runner, "full") }
            try environment.allowAgents(on: name)
            let session = try MCPSession(environment: environment, machine: name, allowing: false)
            defer { session.close() }

            try environment.run(environment.cli, "agents", "profile", runner, "read-only")
            let refused = try agent("click", name, "10", "10", "--json")
            let served = try session.call(
                "input_actions", ["vm": name, "actions": [["action": "click", "coordinate": [10, 10]]]])
            #expect(
                refused.status == 1 && Self.error(refused)["code"] as? String == "notPermitted", "\(refused.errors)")
            #expect(MCPSession.text(of: served).contains("profile, read-only,"), "\(served)")

            try environment.run(environment.cli, "agents", "profile", runner, "full")
            try environment.run(environment.cli, "agents", "revoke", runner, "--vm", name)
            let asked = try agent("click", name, "10", "10", "--json")
            #expect(asked.status == 75 && Self.error(asked)["code"] as? String == "approvalPending", "\(asked.errors)")

            try environment.allowAgents(on: name)
            #expect(try agent("click", name, "10", "10").worked)
            let held = try environment.info(of: name).control?.holder
            #expect(
                held?.session.process?.processIdentifier == getpid(),
                "the runner's session holds the lease: \(String(describing: held))")
            let waiting = try session.call("control_acquire", ["vm": name, "wait_seconds": 5])
            #expect((waiting["structuredContent"] as? [String: Any])?["error"] != nil, "\(waiting)")
            #expect(MCPSession.text(of: waiting).contains("drives this machine until"), "controlHeld: \(waiting)")
            #expect(try agent("call", "control_release", #"{"vm": "\#(name)"}"#).worked)
            let taken = try session.call("control_acquire", ["vm": name, "wait_seconds": 5])
            #expect(taken["isError"] == nil, "\(taken)")
            _ = try session.call("control_release", ["vm": name])

            #expect(try agent("click", name, "10", "10").worked)
            try environment.run(environment.cli, "vm", "control", name, "--pause")
            let paused = try agent("click", name, "10", "10", "--json")
            #expect(
                paused.status == 75 && Self.error(paused)["code"] as? String == "controlPausedByPerson",
                "\(paused.errors)")
            try environment.run(environment.cli, "vm", "control", name, "--resume")
            #expect(try agent("click", name, "10", "10").worked)
        }

        @Test(.timeLimit(.minutes(20))) func jobsClonesAndUndoBelongToTheSession() async throws {
            let environment = try #require(environment)
            let name = try machine("agcli-session", in: environment)
            defer { environment.remove(name) }
            try environment.allowAgents(on: name)
            try environment.allowAgentsToMakeMachines()

            let started = try agent(
                "call", "vm_exec", #"{"vm": "\#(name)", "argv": ["sleep", "120"], "background": true}"#, "--json")
            let job = try #require(Self.output(started)["job"] as? String, "\(started.output) \(started.errors)")
            let cancelled = try agent("call", "job_cancel", #"{"job": "\#(job)"}"#, "--json")
            #expect(cancelled.worked, "another command of the session cancels the job: \(cancelled.errors)")

            let clone = "\(name)-bound"
            defer { environment.remove(clone) }
            let cloned = try agent(
                "call", "vm_clone",
                #"{"source": "\#(name)", "name": "\#(clone)", "ephemeral": true, "bind_to_session": true}"#, "--json")
            let owner = Self.output(cloned)["owner"] as? [String: Any]
            #expect(owner?["processIdentifier"] as? Int == Int(getpid()), "\(cloned.output) \(cloned.errors)")

            let file = "/tmp/agcli-undo.txt"
            #expect(
                try agent("call", "vm_write_file", #"{"vm": "\#(name)", "path": "\#(file)", "content": "Agent text"}"#)
                    .worked)
            try environment.run(environment.cli, "vm", "undo-session", name, "--yes")
            _ = try await environment.eventually(timeout: .seconds(180)) {
                (try? environment.run(environment.cli, "vm", "exec", name, "--", "true")) != nil
            }
            let gone = try IntegrationEnvironment.finished(
                environment.cli, ["vm", "exec", name, "--", "test", "-e", file])
            #expect(gone.status == 1, "Undo Agent Session took the file back")
            let again = try agent("screenshot", name, "--json")
            #expect(again.status == 75 && Self.error(again)["code"] as? String == "approvalPending", "\(again.errors)")
        }

        // On the test guest, which reports what reaches its keyboard: a key one command holds stays down for the next,
        // and a command sent SIGTERM mid-hold lets its key go and ends by SIGTERM.
        @Test(.timeLimit(.minutes(10))) func heldKeysFollowTheSession() async throws {
            let environment = try #require(environment)
            let display = DisplayControl()
            let spec = try await display.startMachine(named: "agcli-keys", in: environment)
            defer { display.stop(spec, in: environment) }
            try environment.allowAgents(on: spec.name)
            func seen(_ code: String, _ value: Int, since mark: Int) -> Bool {
                display.events(since: mark, on: spec, in: environment).contains(
                    DisplayControl.InputEvent(code: code, value: value))
            }

            var mark = environment.console(of: spec).count
            #expect(try agent("actions", spec.name, #"[{"action": "key_down", "key": "shift"}]"#).worked)
            #expect(try await environment.eventually(timeout: .seconds(5)) { seen("KEY_LEFTSHIFT", 1, since: mark) })
            try await Task.sleep(for: .seconds(2))
            #expect(!seen("KEY_LEFTSHIFT", 0, since: mark), "the key stays down after its command exits")
            mark = environment.console(of: spec).count
            #expect(try agent("actions", spec.name, #"[{"action": "key_up", "key": "shift"}]"#).worked)
            #expect(try await environment.eventually(timeout: .seconds(5)) { seen("KEY_LEFTSHIFT", 0, since: mark) })

            mark = environment.console(of: spec).count
            let holding = Process()
            holding.executableURL = environment.cli
            holding.arguments = [
                "agent", "actions", spec.name, #"[{"action": "hold_key", "text": "alt", "duration": 60}]"#,
            ]
            holding.standardOutput = FileHandle.nullDevice
            holding.standardError = FileHandle.nullDevice
            try holding.run()
            #expect(try await environment.eventually(timeout: .seconds(10)) { seen("KEY_LEFTALT", 1, since: mark) })
            mark = environment.console(of: spec).count
            holding.terminate()
            holding.waitUntilExit()
            #expect(holding.terminationReason == .uncaughtSignal && holding.terminationStatus == SIGTERM)
            #expect(try await environment.eventually(timeout: .seconds(5)) { seen("KEY_LEFTALT", 0, since: mark) })
        }

        @Test(.timeLimit(.minutes(20))) func theTrailAndTheRecordingNameTheSession() async throws {
            let environment = try #require(environment)
            let name = try machine("agcli-trail", in: environment)
            defer { environment.remove(name) }
            try environment.run(environment.cli, "vm", "set", name, "--record", "on")
            try environment.allowAgents(on: name)

            for words in [["screenshot", name], ["click", name, "20", "20"], ["text", name]] {
                #expect(try agent(words + ["--json"]).worked, "\(words)")
            }

            // Screenshot, input and guest calls name the machine by its id alone, which `audit show <name>` maps.
            let calls = try environment.auditRecords(of: name).filter { $0.type == .call && $0.by?.kind == .agent }
            let runner = AgentClient(
                signature: try SystemCodeIdentity(processes: SystemProcessMonitor())
                    .signature(ofExecutable: IntegrationEnvironment.runner))
            #expect(calls.allSatisfy { $0.by?.client == runner.name }, "\(calls)")
            let tools = Set(calls.compactMap(\.tool?.name))
            #expect(tools.isSuperset(of: ["screen_capture", "input_actions", "screen_text"]), "\(tools)")
            let sessions = Set(calls.compactMap(\.by?.session))
            #expect(sessions.count == 1 && sessions.first?.hasPrefix("\(getpid())@") == true, "\(sessions)")
            // A recording counts its calls once it closes, and this process's session stays open: the setting closes it.
            try environment.run(environment.cli, "vm", "set", name, "--record", "off")
            let recording = try #require(try await environment.recording(of: name) { $0.closed != nil })
            #expect(recording.session == sessions.first && (recording.calls ?? 0) >= 3, "\(recording)")
            let opened = try environment.auditRecords(session: try #require(sessions.first))
                .filter { $0.type == .session }
            #expect(opened.count == 1 && opened.first?.detail["transport"] == "command", "\(opened)")
        }

        // Use a clone for element, clipboard and sign-in checks so the Windows base stays unchanged.
        @Test(
            .enabled(if: windows != nil, "Set OSMATES_AGENT_CLI_WINDOWS to a running clone of the Windows base."),
            .timeLimit(.minutes(20)))
        func windowsElementsClipboardAndSignIn() async throws {
            let environment = try #require(environment)
            let name = try #require(Self.windows)
            try environment.allowAgents(on: name)
            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }

            let listed = try agent("elements", name, "--scope", "screen", "--max-depth", "6", "--json")
            expectSame(
                listed, try session.call("screen_elements", ["vm": name, "scope": "screen", "max_depth": 6]), "elements"
            )
            let elements = (Self.output(listed)["elements"] as? [String: Any])?["guestData"] as? [[String: Any]] ?? []
            let focusable = try #require(
                elements.first { ($0["actions"] as? [String])?.contains("focus") == true }?["ref"] as? String,
                "\(listed.output.prefix(400))")
            let acted = try agent("act", name, focusable, "focus", "--json")
            #expect(acted.worked, "\(acted.errors)")
            try giveBack(name)
            // The next command of the session compares with the read this one got (ADR-0142).
            let interactive = try agent("elements", name, "--mode", "interactive", "--json")
            let read = try #require(Self.output(interactive)["readId"] as? String, "\(interactive.output.prefix(400))")
            let since = try agent("elements", name, "--since", read, "--json")
            #expect(since.worked, "\(since.errors)")
            for key in ["elements", "removed"] {
                let listed = (Self.output(since)[key] as? [String: Any])?["guestData"] as? [Any]
                #expect(listed?.isEmpty == true, "\(key): \(since.output.prefix(400))")
            }
            try giveBack(name)
            for (words, tool, arguments) in [
                (
                    ["clipboard", "write", name, "--text", "Agent text"], "vm_write_clipboard",
                    ["vm": name, "text": "Agent text"] as [String: Any]
                ),
                (["clipboard", "read", name, "--part", "text"], "vm_read_clipboard", ["vm": name, "part": "text"]),
                (["sign-in", name], "vm_sign_in", ["vm": name]),
            ] {
                let command = try agent(words + ["--json"])
                try giveBack(name)
                let served = try session.call(tool, arguments)
                try giveBack(name, session)
                expectSame(command, served, words.joined(separator: " "))
            }
        }
    }
}

// What the test runner's commands see of the user database's home.
enum AgentRun {
    static var home: URL {
        var record = passwd()
        var found: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 4096)
        guard getpwuid_r(getuid(), &record, &buffer, buffer.count, &found) == 0, let directory = found?.pointee.pw_dir
        else { return FileManager.default.homeDirectoryForCurrentUser }
        return URL(filePath: String(cString: directory), directoryHint: .isDirectory)
    }
}
