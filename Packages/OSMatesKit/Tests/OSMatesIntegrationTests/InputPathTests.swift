import Foundation
import OSMatesDomain
import Testing

// FX-43 (ADR-0074 point 16): what each phase of `input_actions` takes, from the signposts of `osmates mcp`, osmatesd and
// the worker. The tables go into ADR-0074's Measurements; nothing here bounds a time.
extension IntegrationTests {
    @Suite(.serialized) struct InputPath {
        let environment = IntegrationEnvironment.current

        static var shift: [String: Any] { ["action": "key", "text": "shift"] }

        func press(_ session: MCPSession, on machine: String) throws {
            let result = try session.call("input_actions", ["vm": machine, "actions": [Self.shift]])
            #expect(result["isError"] as? Bool != true, "\(MCPSession.text(of: result))")
        }

        // Each call's begin to the end of the worker's synthesize within it.
        static func lineToKeys(_ calls: [SignpostStream.Interval], _ intervals: [SignpostStream.Interval]) -> [Double] {
            calls.compactMap { call in
                SignpostStream.within(call, intervals).first { $0.phase == "synthesize" }.map {
                    Double($0.end - call.begin) / 1_000_000
                }
            }
        }

        static func print(_ title: String, _ intervals: [SignpostStream.Interval], lineToKeys: [Double]) {
            Swift.print("\(title): process | phase | name | n | median ms | p95 ms")
            for line in SignpostStream.table(intervals) {
                Swift.print("  \(line)")
            }
            Swift.print("  all | line to keys | | \(SignpostStream.summary(lineToKeys))")
        }

        // A library Linux machine, a lease held, and 200 presses of Shift one after another.
        @Test(.timeLimit(.minutes(15))) func timesTwoHundredKeyPresses() async throws {
            let environment = try #require(environment)
            let name = "input-path-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--cpus", "2", "--memory", "2G", "--disk", "8G", "--user",
                "osmates", "--display", "1280x800")
            defer { environment.remove(name) }
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            let stream = try SignpostStream(into: environment.workDirectory.appending(path: "\(name)-signposts.ndjson"))
            defer { stream.stop() }
            try await stream.waitUntilLive()
            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }
            try press(session, on: name)

            let held = stream.mark("held")
            for _ in 0..<200 {
                try press(session, on: name)
            }
            stream.stop()

            let since = try #require(try stream.time(of: held), "the stream's mark of the held lease")
            let intervals = try stream.intervals().closed.filter { $0.begin >= since }
            let calls = intervals.filter { $0.phase == "call" && $0.message == "input_actions" }
            Self.print(
                "200 presses on a held lease of \(name)", intervals, lineToKeys: Self.lineToKeys(calls, intervals))
            #expect(calls.count >= 190, "\(calls.count) calls")
            #expect(intervals.filter { $0.phase == "step" }.count >= 190)
            #expect(intervals.filter { $0.phase == "synthesize" }.count >= 190)
            let displayReads = intervals.filter { $0.process == "osmatesd" && $0.phase == "worker" }
                .filter { $0.message == "displayState" }
            #expect(
                (190...205).contains(displayReads.count),
                "osmatesd asked the worker for the display \(displayReads.count) times")
        }

        // The test guest from a spec file, as DisplayControl starts it: 20 new sessions each press Shift once, from the
        // keyboard and after a pointer action by turns, as the kill test's sessions do.
        @Test(.timeLimit(.minutes(10))) func timesTheFirstKeyOfTwentySessions() async throws {
            let environment = try #require(environment)
            let display = DisplayControl()
            let spec = try await display.startMachine(named: "input-path-first", in: environment)
            defer { display.stop(spec, in: environment) }
            let stream = try SignpostStream(
                into: environment.workDirectory.appending(path: "input-path-first-signposts.ndjson"))
            defer { stream.stop() }
            try await stream.waitUntilLive()

            var keyboard: Set<Int32> = []
            var pointer: Set<Int32> = []
            for index in 0..<20 {
                let free = try await environment.eventually(timeout: .seconds(10)) {
                    (try? environment.run(environment.cli, "vm", "control", spec.name))?.contains("No agent") == true
                }
                #expect(free, "the session before still drives \(spec.name)")
                let session = try MCPSession(environment: environment, machine: spec.name)
                _ = try session.call("vm_info", ["vm": spec.name])
                if index.isMultiple(of: 2) {
                    try environment.run(environment.cli, "vm", "key", spec.name, "shift")
                    keyboard.insert(session.processIdentifier)
                } else {
                    try environment.run(environment.cli, "vm", "move", spec.name, "300", "200")
                    pointer.insert(session.processIdentifier)
                }
                try press(session, on: spec.name)
                session.close()
            }
            stream.stop()

            let intervals = try stream.intervals().closed
            for (title, sessions) in [("from the keyboard", keyboard), ("after a pointer action", pointer)] {
                let calls = intervals.filter {
                    $0.phase == "call" && $0.message == "input_actions" && sessions.contains($0.processID)
                }
                let within = calls.flatMap { SignpostStream.within($0, intervals) }
                let lineToKeys = Self.lineToKeys(calls, intervals)
                Self.print("The first press of 10 sessions \(title)", calls + within, lineToKeys: lineToKeys)
                #expect(lineToKeys.count >= 9, "\(lineToKeys.count) presses \(title) with their keys")
            }
        }
    }
}
