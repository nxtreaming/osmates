import Foundation
import OSMatesDomain
import OSMatesPlatform
import Testing

// Pressing the sheet needs Accessibility, and the pause test clicks for real: only a person at an idle Mac runs them.
extension IntegrationTests {
    @Suite(.serialized) struct AgentSafety {
        let environment = IntegrationEnvironment.current
        static let app = "com.osmates.OSMates"
        static let worker = "com.osmates.OSMates.Worker"

        // A library machine with a screen, which has snapshots, running with its agent.
        func machine(_ prefix: String, in environment: IntegrationEnvironment) throws -> String {
            let name = "\(prefix)-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates",
                "--display", "1280x800")
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            return name
        }

        func text(_ result: [String: Any]) -> String {
            MCPSession.text(of: result)
        }

        func revoke(_ environment: IntegrationEnvironment) {
            _ = try? environment.run(environment.cli, "agents", "revoke", IntegrationEnvironment.runner)
        }

        // The Agent Question window, opened by the question's link as the notification's click opens it, names the
        // runner by its signature; For 24 Hours and Allow, then after a revocation Don't Allow, and the window goes.
        @Test(.enabled(if: Accessibility.isTrusted), .timeLimit(.minutes(10)))
        func aNewClientIsAskedOnTheMac() async throws {
            let environment = try #require(environment)
            let name = try machine("safety-ask", in: environment)
            defer { environment.remove(name) }
            revoke(environment)
            let session = try MCPSession(environment: environment, machine: name, allowing: false)
            defer { session.close() }
            let replies = QuestionReplies()
            let signature = try SystemCodeIdentity(processes: SystemProcessMonitor())
                .signature(ofExecutable: IntegrationEnvironment.runner)
            let runner = AgentClient(signature: signature)

            let asked = try replies.call(session, "screen_capture", ["vm": name, "max_long_edge": 256])
            #expect(text(asked).contains("asking the person on the Mac"), "\(text(asked))")
            let window = try #require(
                try await environment.openQuestion(
                    session: session, machine: name, replies: replies,
                    matching: { if case .grant(let grant) = $0 { grant.needed == [.observe] } else { false } }))
            let title = try #require(try await window.waitForElement("question.title"))
            let words = try #require(Accessibility.value(of: title))
            #expect(words.contains(runner.name), "\(words)")
            let duration = try #require(try await window.waitForElement("question.duration"))
            #expect(try await Accessibility.choose("For 24 Hours", in: duration))
            let allow = try #require(try await window.waitForElement("question.allow"))
            #expect(Accessibility.press(allow))
            let captured = try replies.call(session, "screen_capture", ["vm": name, "max_long_edge": 256])
            #expect(captured["isError"] == nil, "\(text(captured))")

            revoke(environment)
            let asking = Task { _ = try replies.call(session, "screen_capture", ["vm": name, "max_long_edge": 256]) }
            let deniedWindow = try #require(
                try await environment.openQuestion(
                    session: session, machine: name, replies: replies,
                    matching: { if case .grant(let grant) = $0 { grant.needed == [.observe] } else { false } }))
            let deny = try #require(try await deniedWindow.waitForElement("question.deny"))
            #expect(Accessibility.press(deny))
            try await asking.value
            let refused = try replies.call(session, "screen_capture", ["vm": name, "max_long_edge": 256])
            #expect(text(refused).contains("did not allow"), "\(text(refused))")
            #expect(
                try await deniedWindow.waitForElement("question.window", timeout: .seconds(3), expectsAbsent: true)
                    == nil)
        }

        @Test(.enabled(if: Accessibility.isTrusted), .timeLimit(.minutes(10)))
        func aCopyAsksEachTimeUnlessTheFolderIsAllowed() async throws {
            let environment = try #require(environment)
            let name = try machine("safety-copy", in: environment)
            defer { environment.remove(name) }
            let folder = environment.workDirectory.appending(path: "safety-copies", directoryHint: .isDirectory)
            try? FileManager.default.removeItem(at: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }
            let replies = QuestionReplies()
            // Whether the copy went through.
            let pull = { @Sendable (file: String) throws -> Bool in
                try replies.call(
                    session,
                    "vm_pull",
                    [
                        "vm": name, "guest_path": "/etc/hostname", "host_path": folder.appending(path: file).path,
                        "wait_seconds": 30,
                    ])["isError"] == nil
            }

            // This Copy Only is the window's first choice.
            func copyQuestion(_ file: String) async throws -> QuestionWindow {
                try #require(
                    try await environment.openQuestion(
                        session: session, machine: name, replies: replies,
                        matching: {
                            guard case .copy(let copy) = $0 else { return false }
                            return copy.direction == .toMac && copy.guestPath == "/etc/hostname"
                                && URL(filePath: copy.hostPath).resolvingSymlinksInPath().standardizedFileURL
                                    == folder.appending(path: file).resolvingSymlinksInPath().standardizedFileURL
                        }))
            }
            let first = Task { try pull("one.txt") }
            let firstWindow = try await copyQuestion("one.txt")
            let thisOnce = try #require(try await firstWindow.waitForElement("question.allow"))
            #expect(Accessibility.press(thisOnce))
            #expect(try await first.value)

            let second = Task { try pull("two.txt") }
            let secondWindow = try await copyQuestion("two.txt")
            let deny = try #require(try await secondWindow.waitForElement("question.deny"))
            #expect(Accessibility.press(deny))
            #expect(try await second.value == false, "each copy asks")

            // The window's folder choice gives the same grant as the command line.
            try environment.allowAgents(on: name, scopes: [.hostTransfer], folders: [folder])
            #expect(try pull("three.txt"))
            let outside = environment.workDirectory.appending(path: "safety-outside.txt")
            defer { try? FileManager.default.removeItem(at: outside) }
            let asked = try replies.call(
                session,
                "vm_pull", ["vm": name, "guest_path": "/etc/hostname", "host_path": outside.path, "wait_seconds": 0])
            #expect(text(asked).contains("asking the person"), "\(text(asked))")
        }

        // Runs with the command line alone: the snapshot a session starts with, and Undo Agent Session.
        @Test(.timeLimit(.minutes(10))) func theFirstChangeTakesASessionSnapshot() async throws {
            let environment = try #require(environment)
            let name = try machine("safety-undo", in: environment)
            defer { environment.remove(name) }
            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }

            let made = try session.call("vm_exec", ["vm": name, "argv": ["touch", "/root/agent-was-here"]])
            #expect(text(made).contains("status 0"), "\(text(made))")
            let snapshots = try environment.run(environment.cli, "snapshot", "list", name)
            #expect(snapshots.contains("Before "), "\(snapshots)")
            _ = try session.call("control_release", ["vm": name])
            _ = try session.call("vm_exec", ["vm": name, "argv": ["true"]])
            let again = try environment.run(environment.cli, "snapshot", "list", name)
            #expect(
                again.components(separatedBy: "Before ").count == snapshots.components(separatedBy: "Before ").count)

            let undone = try environment.run(environment.cli, "vm", "undo-session", name, "--yes")

            #expect(
                try await environment.eventually(timeout: .seconds(120)) {
                    (try? environment.exec(name, ["test", "-e", "/root/agent-was-here"]))?.exitCode == 1
                })
            // ADR-0079: the machine as the agent left it is saved first.
            #expect(undone.contains("The machine as it was is snapshot \"Before undoing "), "\(undone)")
            let next = try session.call("vm_exec", ["vm": name, "argv": ["true"], "wait_seconds": 0])
            #expect(text(next).contains("asking the person"), "\(text(next))")
        }

        // Two agent inputs, then the person's click in the display: the next input waits for them.
        @Test(.enabled(if: Accessibility.isTrusted), .timeLimit(.minutes(10)))
        func touchingTheWindowPausesTheAgent() async throws {
            let environment = try #require(environment)
            let name = try machine("safety-pause", in: environment)
            defer { environment.remove(name) }
            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }
            let keys: [String: Any] = ["vm": name, "actions": [["action": "key", "text": "shift"]]]
            #expect(try session.call("input_actions", keys)["isError"] == nil)
            #expect(try session.call("input_actions", keys)["isError"] == nil)
            #expect(!(try environment.run(environment.cli, "vm", "events", name)).contains("is paused"))

            // A machine started from the command line shows its window without taking the focus.
            let accessory = try #require(try await Accessibility.waitForElement("control.accessory", in: Self.worker))
            let display = try #require(Accessibility.frame(of: accessory))
            Accessibility.click(at: CGPoint(x: display.midX, y: display.maxY + 80))

            let refused = try session.call("input_actions", keys)
            #expect(text(refused).contains("took control"), "\(text(refused))")
            let resume = try #require(try await Accessibility.waitForElement("control.resume", in: Self.worker))
            #expect(Accessibility.press(resume))
            #expect(try session.call("input_actions", keys)["isError"] == nil)
            #expect(try session.call("input_actions", keys)["isError"] == nil)
        }

        @Test(.enabled(if: Accessibility.isTrusted), .timeLimit(.minutes(10)))
        func theAccessoryKeepsTheDisplaySize() async throws {
            let environment = try #require(environment)
            let name = try machine("safety-size", in: environment)
            defer { environment.remove(name) }
            let before = try environment.run(environment.cli, "vm", "info", name)
            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }

            _ = try session.call("control_acquire", ["vm": name])
            #expect(try await Accessibility.waitForElement("control.accessory", in: Self.worker) != nil)
            let during = try environment.run(environment.cli, "vm", "info", name)
            _ = try session.call("control_release", ["vm": name])
            let after = try environment.run(environment.cli, "vm", "info", name)

            let size = { (info: String) in info.firstMatch(of: /Display (\d+) x (\d+)/).map { "\($0.1)x\($0.2)" } }
            #expect(size(before) == size(during) && size(during) == size(after))
        }

        // Runs with the command line alone.
        @Test(.timeLimit(.minutes(10))) func anotherSessionWaitsForTheLease() async throws {
            let environment = try #require(environment)
            let name = try machine("safety-lease", in: environment)
            defer { environment.remove(name) }
            let first = try MCPSession(environment: environment, machine: name)
            defer { first.close() }
            let second = try MCPSession(environment: environment, machine: name)
            defer { second.close() }

            #expect(try first.call("vm_exec", ["vm": name, "argv": ["true"]])["isError"] == nil)
            let refused = try second.call("vm_exec", ["vm": name, "argv": ["true"]])
            #expect(text(refused).contains("drives this machine"), "\(text(refused))")

            _ = try first.call("control_release", ["vm": name])
            #expect(try second.call("vm_exec", ["vm": name, "argv": ["true"]])["isError"] == nil)
        }

        // Runs with the command line alone: an agent's clone is its own, with no shares and its clipboard off, and its
        // maker changes it without a question. The clone stays stopped, so one guest runs.
        @Test(.timeLimit(.minutes(10))) func anAgentsCloneIsItsOwn() async throws {
            let environment = try #require(environment)
            let name = try machine("safety-clone", in: environment)
            let clone = "\(name)-copy"
            defer { environment.remove(name) }
            defer { environment.remove(clone) }
            try environment.allowAgentsToMakeMachines()
            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }

            let cloned = try session.call("vm_clone", ["source": name, "name": clone])
            #expect(cloned["isError"] == nil, "\(text(cloned))")
            let made = try #require(cloned["structuredContent"] as? [String: Any])
            #expect((made["shares"] as? [Any])?.isEmpty ?? true)
            #expect(made["clipboard"] as? String == "off" && made["creator"] as? String != nil, "\(made)")

            let snapshot = try session.call("vm_snapshot", ["vm": clone, "name": "mine", "wait_seconds": 0])
            #expect(snapshot["isError"] == nil, "\(text(snapshot))")
        }

        // Runs with the command line alone.
        @Test(.timeLimit(.minutes(10))) func endingTheSessionMakesTheNextLeaseAsk() async throws {
            let environment = try #require(environment)
            let name = try machine("safety-end", in: environment)
            defer { environment.remove(name) }
            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }
            #expect(try session.call("vm_exec", ["vm": name, "argv": ["true"]])["isError"] == nil)

            let ended = try environment.run(environment.cli, "vm", "control", name, "--end")
            #expect(ended.contains("ended"), "\(ended)")

            let next = try session.call("vm_exec", ["vm": name, "argv": ["true"], "wait_seconds": 0])
            #expect(text(next).contains("asking the person"), "\(text(next))")
        }

        // Runs with the command line alone: `--replace` takes the place of the runner's grants on the machine, as the
        // Agents window's Save does, so what it no longer names asks again and the trail says so (ADR-0107 point 4).
        @Test(.timeLimit(.minutes(10))) func aReplacingAllowTakesThePlaceOfTheGrants() async throws {
            let environment = try #require(environment)
            let name = try machine("safety-replace", in: environment)
            defer { environment.remove(name) }
            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }
            let keys: [String: Any] = ["vm": name, "actions": [["action": "key", "text": "shift"]]]
            #expect(try session.call("input_actions", keys)["isError"] == nil)

            try environment.run(
                environment.cli, "agents", "allow", IntegrationEnvironment.runner, "--vm", name, "--scope", "observe",
                "--for", "24h", "--replace")

            #expect(try session.call("screen_capture", ["vm": name, "max_long_edge": 256])["isError"] == nil)
            let asked = try session.call("input_actions", keys)
            #expect(text(asked).contains("asking the person"), "\(text(asked))")
            let grant = try environment.auditRecords(of: name).last { $0.type == .call && $0.op == "grant" }
            #expect(grant?.detail["replace"] == true, "\(String(describing: grant))")
        }
    }
}
