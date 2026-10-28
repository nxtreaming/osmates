import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

// Recordings of agents' sessions on a library Debian machine, one guest at a time: a session's screens, steps and
// program output export as an ATIF trajectory the trail anchors; OSMates takes no screen of its own while the person
// has the machine; a throwaway clone's recording outlives it; a machine that is off keeps none; agents can't reach
// recordings (ADR-0101). The suite turns recording on only for machines it makes and exports into a temporary folder.
extension IntegrationTests {
    @Suite(.serialized) struct Recording {
        let environment = IntegrationEnvironment.current

        func machine(_ prefix: String, recording: Bool = true, in environment: IntegrationEnvironment) throws -> String
        {
            let name = "\(prefix)-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates",
                "--display", "1280x800")
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            // A console cursor blinks every 200 ms, so its display is never still (ADR-0071 point 5).
            _ = try environment.guestOutput(name, "/bin/sh", "-c", "echo 0 > /sys/class/graphics/fbcon/cursor_blink")
            if recording {
                try environment.run(environment.cli, "vm", "set", name, "--record", "on")
            }
            return name
        }

        static func marker() -> String {
            String(UUID().uuidString.filter(\.isHexDigit).prefix(10).lowercased())
        }

        func text(_ result: [String: Any]) -> String {
            MCPSession.text(of: result)
        }

        @Test(.timeLimit(.minutes(15))) func recordsAnAgentsSessionAndExportsIt() async throws {
            let environment = try #require(environment)
            let name = try machine("rec-export", in: environment)
            defer { environment.remove(name) }
            let marker = Self.marker()
            let session = try MCPSession(environment: environment, machine: name)
            let capture = try session.call("screen_capture", ["vm": name])
            #expect(capture["isError"] as? Bool != true, "\(text(capture))")
            let captureID = session.lastID
            let shift = try session.call(
                "input_actions", ["vm": name, "actions": [["action": "key", "text": "shift"]]])
            #expect(shift["isError"] as? Bool != true, "\(text(shift))")
            let shiftID = session.lastID
            let typed = try session.call("type_text", ["vm": name, "text": "typed-\(marker)"])
            #expect(typed["isError"] as? Bool != true, "\(text(typed))")
            let typeID = session.lastID
            let script = "printf 'rec-%s\\n\\303\\251\\n' \(marker); sleep 1; printf 'err-%s\\n' \(marker) >&2; exit 3"
            let exec = try session.call("vm_exec", ["vm": name, "argv": ["/bin/sh", "-c", script]])
            let execID = session.lastID
            #expect(text(exec).contains("rec-\(marker)"), "\(text(exec))")
            session.close()

            let recording = try #require(
                try await environment.recording(of: name) { $0.closed != nil }, "a closed recording of \(name)")
            #expect(recording.client == IntegrationEnvironment.runner, "\(recording)")
            let folder = try environment.export(recording.id)
            defer { try? FileManager.default.removeItem(at: folder) }
            let document = try IntegrationEnvironment.trajectory(in: folder)
            #expect(document.schemaVersion == "ATIF-v1.6")
            #expect(
                document.steps.contains {
                    $0.extra?.osmates.event == "controlStarted" && !$0.images.isEmpty
                }, "the lease's screen, or the agent's own before it when the frame was unchanged")
            let agentSteps = document.steps.filter { $0.source == .agent }
            for (tool, id) in [
                ("screen_capture", captureID), ("input_actions", shiftID), ("type_text", typeID), ("vm_exec", execID),
            ] {
                let step = agentSteps.first { $0.toolCalls?.first?.toolCallID == "\(id)" }
                #expect(step?.toolCalls?.first?.functionName == tool, "\(tool) #\(id)")
                #expect(step?.toolCalls?.first?.arguments.isEmpty == true)
                #expect(step?.images.isEmpty == false, "\(tool) #\(id) has an image")
            }
            for file in try IntegrationEnvironment.files(in: folder) {
                #expect(
                    try Data(contentsOf: file).range(of: Data("typed-\(marker)".utf8)) == nil,
                    "\(file.lastPathComponent) holds the typed text")
            }

            // The agent's screenshot is the PNG whose SHA-256 the trail has.
            let records = try environment.auditRecords(of: name)
            let call = try #require(
                records.first {
                    $0.type == .call && $0.tool == AuditToolCall(name: "screen_capture", call: "\(captureID)")
                })
            let digest = try #require(
                records.first { $0.type == .result && $0.ref == call.seq }?.detail["sha256"]?.string)
            let captureStep = try #require(agentSteps.first { $0.toolCalls?.first?.toolCallID == "\(captureID)" })
            #expect(captureStep.images.contains("images/\(digest).png"), "\(captureStep.images)")
            #expect(
                AuditDigest.sha256Hex(try Data(contentsOf: folder.appending(path: "images/\(digest).png"))) == digest)

            // A Shift press changes nothing on the console: its step shows the newest screen, marked unchanged.
            let shiftStep = try #require(agentSteps.first { $0.toolCalls?.first?.toolCallID == "\(shiftID)" })
            #expect(shiftStep.extra?.osmates.unchanged == true && shiftStep.extra?.osmates.frames == nil)
            let typeStep = try #require(agentSteps.first { $0.toolCalls?.first?.toolCallID == "\(typeID)" })
            let typeFrame = try #require(typeStep.extra?.osmates.frames?.last, "type_text's after screen")
            #expect(captureStep.extra?.osmates.frames?.contains(typeFrame) == false)

            let execStep = try #require(agentSteps.first { $0.toolCalls?.first?.toolCallID == "\(execID)" })
            let cast = try #require(execStep.extra?.osmates.casts?.first, "vm_exec's cast")
            let (header, events) = try IntegrationEnvironment.asciicast(folder.appending(path: cast))
            #expect(header["version"] as? Int == 2 && header["width"] as? Int == 80)
            let output = events.filter { $0.code == "o" }.map(\.data).joined()
            #expect(output == "rec-\(marker)\r\né\r\nerr-\(marker)\r\n", "\(output.debugDescription)")
            #expect(events.last?.code == "m" && events.last?.data == "exit 3", "\(String(describing: events.last))")
        }

        @Test(.timeLimit(.minutes(15))) func takesNoScreenOfItsOwnWhileThePersonHasTheMachine() async throws {
            let environment = try #require(environment)
            let name = try machine("rec-person", in: environment)
            defer { environment.remove(name) }
            let session = try MCPSession(environment: environment, machine: name)
            _ = try session.call("type_text", ["vm": name, "text": "a"])
            try environment.run(environment.cli, "vm", "control", name, "--pause")
            // The person changes the console while the agent waits.
            _ = try environment.guestOutput(name, "/bin/sh", "-c", "echo paused > /dev/tty1")
            let refused = try session.call("type_text", ["vm": name, "text": "b"])
            #expect(refused["isError"] as? Bool == true, "\(text(refused))")
            let refusedID = session.lastID
            let capture = try session.call("screen_capture", ["vm": name])
            #expect(capture["isError"] as? Bool != true, "\(text(capture))")
            let captureID = session.lastID
            try environment.run(environment.cli, "vm", "control", name, "--resume")
            try await Task.sleep(for: .seconds(3))
            session.close()

            let recording = try #require(try await environment.recording(of: name) { $0.closed != nil })
            let folder = try environment.export(recording.id)
            defer { try? FileManager.default.removeItem(at: folder) }
            let document = try IntegrationEnvironment.trajectory(in: folder)
            let steps = document.steps
            let refusedStep = try #require(steps.first { $0.toolCalls?.first?.toolCallID == "\(refusedID)" })
            #expect(refusedStep.extra?.osmates.frames == nil, "no screen after a refused call")
            let captureStep = try #require(steps.first { $0.toolCalls?.first?.toolCallID == "\(captureID)" })
            #expect(captureStep.extra?.osmates.unchanged == nil && !captureStep.images.isEmpty, "the agent's own")
            #expect(
                steps.contains { $0.extra?.osmates.event == "controlResumed" && !$0.images.isEmpty },
                "the screen when the person gave the machine back")

            let records = try environment.auditRecords(of: name)
            let paused = try #require(records.first { $0.op == "controlPaused" }?.date)
            let resumed = try #require(records.last { $0.op == "controlResumed" }?.date)
            let index = try String(contentsOf: recording.folder.appending(path: "index.jsonl"), encoding: .utf8)
            let own = index.split(separator: "\n").compactMap { try? RecordingIndexLine.parse(Data($0.utf8)) }
                .filter { $0.type == .screen && $0.cause != .agent }
            #expect(
                !own.contains { $0.date.map { $0 > paused && $0 < resumed } ?? false },
                "no screen of OSMates' own while the person had the machine: \(own)")
        }

        @Test(.timeLimit(.minutes(20))) func keepsAThrowawayClonesRecording() async throws {
            let environment = try #require(environment)
            let name = try machine("rec-source", recording: false, in: environment)
            defer { environment.remove(name) }
            try environment.run(environment.cli, "vm", "stop", name)
            let clone = "\(name)-sbx"
            try environment.run(environment.cli, "vm", "clone", name, clone, "--preset", "agent-sandbox")
            defer { environment.remove(clone) }
            #expect(
                try environment.run(environment.cli, "vm", "info", clone).contains("Recording: screens and output,"))
            try environment.run(environment.cli, "vm", "start", clone, "--wait", "agent")
            let session = try MCPSession(environment: environment, machine: clone)
            _ = try session.call("screen_capture", ["vm": clone])
            _ = try session.call("vm_exec", ["vm": clone, "argv": ["/bin/echo", "sandbox"]])
            _ = try session.call("vm_stop", ["vm": clone, "wait_seconds": 120])
            #expect(
                try await environment.eventually(timeout: .seconds(120)) {
                    !(try environment.run(environment.cli, "vm", "list")).contains(clone)
                }, "the clone deletes itself")
            session.close()

            let recording = try #require(try await environment.recording(of: clone) { $0.closed != nil })
            #expect(recording.reason == .machineDeleted, "\(recording)")
            let folder = try environment.export(recording.id)
            try? FileManager.default.removeItem(at: folder)
        }

        @Test(.timeLimit(.minutes(10))) func recordsNothingOnAMachineThatIsOff() async throws {
            let environment = try #require(environment)
            let name = try machine("rec-off", recording: false, in: environment)
            defer { environment.remove(name) }
            let session = try MCPSession(environment: environment, machine: name)
            _ = try session.call("screen_capture", ["vm": name])
            _ = try session.call("type_text", ["vm": name, "text": "off"])
            session.close()
            #expect(try environment.recordings(of: name).isEmpty)
            let id = try environment.machineID(of: name)
            #expect(
                !FileManager.default.fileExists(
                    atPath: IntegrationEnvironment.recordingsFolder.appending(path: id).path(percentEncoded: false)))
        }

        // What the ADR's Evidence takes: a typed key's call time with recording off and on, a 100 ms hold, a lease's
        // first change with and without its screen, the bytes of a screen and a step, and the export's time.
        @Test(.timeLimit(.minutes(20))) func measuresWhatRecordingAddsToASession() async throws {
            let environment = try #require(environment)
            let name = try machine("rec-measure", recording: false, in: environment)
            defer { environment.remove(name) }
            func timed(_ session: MCPSession, _ tool: String, _ arguments: [String: Any]) throws -> Duration {
                let started = ContinuousClock.now
                let result = try session.call(tool, arguments)
                #expect(result["isError"] as? Bool != true, "\(tool): \(text(result))")
                return ContinuousClock.now - started
            }
            let key: [String: Any] = ["vm": name, "actions": [["action": "type", "text": "x"]]]
            let off = try MCPSession(environment: environment, machine: name)
            let leaseOff = try timed(off, "input_actions", key)
            let typedOff = try (0..<50).map { _ in try timed(off, "input_actions", key) }
            off.close()
            try await Task.sleep(for: .seconds(1))
            try environment.run(environment.cli, "vm", "set", name, "--record", "on")
            let on = try MCPSession(environment: environment, machine: name)
            let leaseOn = try timed(on, "input_actions", key)
            let typedOn = try (0..<50).map { _ in try timed(on, "input_actions", key) }
            let hold = try timed(
                on, "input_actions",
                ["vm": name, "actions": [["action": "hold_key", "text": "shift", "duration": 0.1]]])
            on.close()

            let recording = try #require(try await environment.recording(of: name) { $0.closed != nil })
            let started = ContinuousClock.now
            let folder = try environment.export(recording.id)
            let export = ContinuousClock.now - started
            defer { try? FileManager.default.removeItem(at: folder) }
            let images = try IntegrationEnvironment.files(in: folder).filter { $0.path.contains("/images/") }
            let imageBytes = try images.reduce(0) { $0 + (try Data(contentsOf: $1).count) }
            let steps = try IntegrationEnvironment.trajectory(in: folder).steps.filter { $0.source == .agent }.count
            print(
                "SF-08 measure (Debian, cursor blink off): typed key off p50 \(Self.percentile(typedOff, 50)) "
                    + "p95 \(Self.percentile(typedOff, 95)), on p50 \(Self.percentile(typedOn, 50)) "
                    + "p95 \(Self.percentile(typedOn, 95)); lease's first change off \(leaseOff), on \(leaseOn); "
                    + "100 ms hold \(hold); \(images.count) screens, \(imageBytes / max(images.count, 1)) bytes a screen, "
                    + "\(recording.bytes / UInt64(max(steps, 1))) bytes a step, recording \(recording.bytes) bytes; "
                    + "export \(export)")
            #expect(hold < .seconds(1), "a 100 ms hold took \(hold)")
            #expect(Self.percentile(typedOn, 95) < Self.percentile(typedOff, 95) + .seconds(2), "bounded by 2 s")
        }

        static func percentile(_ values: [Duration], _ percent: Int) -> Duration {
            let sorted = values.sorted()
            guard !sorted.isEmpty else { return .zero }
            return sorted[min(sorted.count - 1, (sorted.count * percent) / 100)]
        }

        @Test(.timeLimit(.minutes(10))) func keepsRecordingsAwayFromAgents() async throws {
            let environment = try #require(environment)
            let name = try machine("rec-reach", in: environment)
            defer { environment.remove(name) }
            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }
            let tools = try session.toolNames()
            #expect(tools.count == 39 && !tools.contains { $0.contains("record") }, "\(tools)")
            let target = IntegrationEnvironment.recordingsFolder.appending(path: "x.txt")
            let pulled = try session.call(
                "vm_pull", ["vm": name, "guest_path": "/etc/hostname", "host_path": target.path, "wait_seconds": 30])
            #expect(text(pulled).contains("OSMates' own folders"), "\(text(pulled))")
            let excluded = try environment.run(
                URL(filePath: "/usr/bin/tmutil"), "isexcluded",
                IntegrationEnvironment.recordingsFolder.path(percentEncoded: false))
            #expect(excluded.contains("[Excluded]"), "\(excluded)")
        }
    }
}

extension IntegrationEnvironment {
    static let recordingsFolder = URL.applicationSupportDirectory.appending(
        path: "OSMates/Recordings", directoryHint: .isDirectory)

    func recordings(of machine: String) throws -> [RecordingSummary] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(
            [RecordingSummary].self, from: Data(run(cli, "recordings", "list", machine, "--json").utf8))
    }

    // The machine's newest recording once it is as `ready` says, as osmatesd closes it after the session ends.
    func recording(of machine: String, _ ready: @escaping (RecordingSummary) -> Bool) async throws -> RecordingSummary?
    {
        var found: RecordingSummary?
        _ = try await eventually(timeout: .seconds(60)) {
            found = try recordings(of: machine).last
            return found.map(ready) ?? false
        }
        return found
    }

    func machineID(of machine: String) throws -> String {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let info = try decoder.decode(MachineInfo.self, from: Data(run(cli, "vm", "info", machine, "--json").utf8))
        return info.status.id.description
    }

    // An export into a new temporary folder, which must exit 0.
    func export(_ id: RecordingID) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(
            path: "osmates-recording-\(UUID().uuidString)", directoryHint: .isDirectory)
        let ended = try Self.finished(cli, ["recordings", "export", id.description, "--to", folder.path])
        #expect(ended.status == 0, "\(ended.output)")
        return folder
    }

    static func trajectory(in folder: URL) throws -> TrajectoryDocument {
        try JSONDecoder().decode(
            TrajectoryDocument.self, from: Data(contentsOf: folder.appending(path: "trajectory.json")))
    }

    static func files(in folder: URL) throws -> [URL] {
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
        return (files?.allObjects as? [URL] ?? []).filter { !$0.hasDirectoryPath }
    }

    // A cast's header and its events' codes and data.
    static func asciicast(_ file: URL) throws -> (header: [String: Any], events: [(code: String, data: String)]) {
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        let header = try JSONSerialization.jsonObject(with: Data((lines.first ?? "").utf8)) as? [String: Any] ?? [:]
        let events = try lines.dropFirst().map { line -> (code: String, data: String) in
            let event = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [Any] ?? []
            return (
                event.count == 3 ? event[1] as? String ?? "" : "", event.count == 3 ? event[2] as? String ?? "" : ""
            )
        }
        return (header, events)
    }
}

extension TrajectoryStep {
    var images: [String] {
        (observation?.results ?? []).flatMap(\.content).compactMap(\.source?.path)
    }
}
