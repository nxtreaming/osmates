import Foundation
import OSMatesDomain
import Testing

// SF-08: an agent's session on the clone with recording on, Notepad driven through MCP, and its export (ADR-0101).
extension IntegrationTests.Windows {
    // Each blink of a caret is a frame of the engine's framebuffer, so with it a step that changes nothing gets a
    // screen. The script prints the blink time before and after.
    static func caretBlink(_ milliseconds: UInt32) -> String {
        """
        Add-Type -Namespace OSMates -Name Caret -MemberDefinition \
        '[DllImport("user32.dll")] public static extern uint GetCaretBlinkTime(); \
        [DllImport("user32.dll")] public static extern bool SetCaretBlinkTime(uint milliseconds);'; \
        $old = [OSMates.Caret]::GetCaretBlinkTime(); \
        if (-not [OSMates.Caret]::SetCaretBlinkTime([uint32]\(milliseconds))) { exit 1 }; \
        "$old $([OSMates.Caret]::GetCaretBlinkTime())"
        """
    }

    func recordsTheSession(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        defer {
            _ = try? environment.run(environment.cli, "vm", "set", name, "--record", "off")
            _ = try? environment.exec(name, ["taskkill.exe", "/f", "/im", "Notepad.exe"])
        }
        _ = try? environment.exec(name, ["taskkill.exe", "/f", "/im", "Notepad.exe"])
        // INFINITE is the blink time of a caret that does not blink (GetCaretBlinkTime).
        let blink = try environment.guestOutput(
            name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command", Self.caretBlink(.max)
        ).split(separator: " ").compactMap { UInt32($0) }
        #expect(blink.last == .max, "the caret's blink time: \(blink)")
        defer {
            if let old = blink.first, old != 0 {
                _ = try? environment.guestOutput(
                    name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command", Self.caretBlink(old))
            }
        }
        let session = try MCPSession(environment: environment, machine: name)
        var isRecording = false
        var recorded: [(tool: String, id: Int)] = []
        var latencies: [String: Duration] = [:]
        func call(_ tool: String, _ arguments: [String: Any], as label: String? = nil) throws -> [String: Any] {
            let started = ContinuousClock.now
            let result = try session.call(tool, arguments)
            latencies[label ?? tool] = ContinuousClock.now - started
            if isRecording {
                recorded.append((tool, session.lastID))
            }
            #expect(result["isError"] as? Bool != true, "\(tool): \(MCPSession.text(of: result))")
            return result
        }
        // notepad.exe as the job's own program leaves no Notepad running, so the shell starts it.
        _ = try call(
            "vm_exec",
            [
                "vm": name, "desktop": true,
                "argv": ["explorer.exe", "shell:AppsFolder\\Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"],
            ], as: "notepad")
        var document: [String: Any]?
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                let listing = try session.call("screen_elements", ["vm": name])
                let elements =
                    ((listing["structuredContent"] as? [String: Any])?["elements"] as? [String: Any])?["guest_data"]
                    as? [[String: Any]] ?? []
                document = elements.first { $0["role"] as? String == "document" }
                return document != nil
            }, "Notepad's document")
        let ref = try #require(document?["ref"] as? String)
        _ = try call("element_action", ["vm": name, "ref": ref, "action": "focus"])
        // A typed key's call time with recording off and on, for the ADR's Evidence.
        let key: [String: Any] = ["vm": name, "actions": [["action": "type", "text": "x"]]]
        func timedKeys() throws -> [Duration] {
            try (0..<50).map { _ in
                _ = try call("input_actions", key, as: "key")
                return latencies["key"] ?? .zero
            }
        }
        let off = try timedKeys()
        try environment.run(environment.cli, "vm", "set", name, "--record", "on")
        isRecording = true
        let on = try timedKeys()
        print(
            "SF-08 measure (Windows): typed key off p50 \(IntegrationTests.Recording.percentile(off, 50)) p95 "
                + "\(IntegrationTests.Recording.percentile(off, 95)), on p50 "
                + "\(IntegrationTests.Recording.percentile(on, 50)) p95 \(IntegrationTests.Recording.percentile(on, 95))"
        )
        // The tree is read before the typing, so it holds no typed text.
        let listing = try call("screen_elements", ["vm": name])
        let elementsID = session.lastID
        let elements =
            ((listing["structuredContent"] as? [String: Any])?["elements"] as? [String: Any])?["guest_data"]
            as? [[String: Any]] ?? []
        let again = try #require(elements.first { $0["role"] as? String == "document" }?["ref"] as? String)
        _ = try call("element_action", ["vm": name, "ref": again, "action": "focus"])
        let marker = IntegrationTests.Recording.marker()
        _ = try call("type_text", ["vm": name, "text": "typed-\(marker)"])
        let typeID = session.lastID
        // The hold's step is compared with the capture, which waits for a still screen: Notepad may still draw after
        // the typing's screen, as a misspelt word's mark.
        let still = try IntegrationEnvironment.finished(
            environment.cli, ["vm", "wait", name, "--until", "stable", "--quiet", "2000", "--timeout", "30"])
        #expect(still.worked, "a still screen with the caret's blink off: \(still.output)\(still.errors)")
        // The taskbar's clock turns each minute, which would change the screen between the capture and the hold.
        let second = Calendar.current.component(.second, from: .now)
        if second >= 50 {
            try await Task.sleep(for: .seconds(62 - second))
        }
        _ = try call("screen_capture", ["vm": name])
        let captureID = session.lastID
        _ = try call(
            "input_actions", ["vm": name, "actions": [["action": "hold_key", "text": "shift", "duration": 0.1]]],
            as: "hold")
        let holdID = session.lastID
        _ = try call("vm_exec", ["vm": name, "argv": ["cmd.exe", "/c", "echo", "rec-\(marker)"]])
        let execID = session.lastID
        session.close()
        print("SF-08 Windows step latencies: \(latencies.mapValues { "\($0)" })")

        let recording = try #require(
            try await environment.recording(of: name) { $0.closed != nil }, "a closed recording of \(name)")
        let started = ContinuousClock.now
        let folder = try environment.export(recording.id)
        let export = ContinuousClock.now - started
        defer { try? FileManager.default.removeItem(at: folder) }
        let trajectory = try IntegrationEnvironment.trajectory(in: folder)
        let agentSteps = trajectory.steps.filter { $0.source == .agent }
        let steps = Dictionary(grouping: agentSteps, by: { $0.toolCalls?.first?.toolCallID ?? "" })
        for (tool, id) in recorded {
            #expect(steps["\(id)"]?.count == 1, "\(tool) #\(id) is one step")
            let step = steps["\(id)"]?.first
            #expect(step?.toolCalls?.first?.functionName == tool, "\(tool) #\(id)")
            #expect(step?.toolCalls?.first?.arguments.isEmpty == true, "\(tool) #\(id)'s arguments")
            #expect(step?.images.isEmpty == false, "\(tool) #\(id) has an image")
        }
        func step(_ id: Int) throws -> TrajectoryStep {
            try #require(steps["\(id)"]?.first, "the step of #\(id)")
        }
        let files = try IntegrationEnvironment.files(in: folder)
        for file in files {
            #expect(
                try Data(contentsOf: file).range(of: Data("typed-\(marker)".utf8)) == nil,
                "\(file.lastPathComponent) holds the typed text")
        }
        let trees = try #require(try step(elementsID).extra?.osmates.trees, "the tree the agent read")
        for tree in trees {
            #expect(FileManager.default.fileExists(atPath: folder.appending(path: tree).path(percentEncoded: false)))
        }
        #expect(try step(typeID).extra?.osmates.frames?.isEmpty == false, "the typing's after screen")

        // The agent's screenshot is the PNG whose SHA-256 the trail has.
        let records = try environment.auditRecords(of: name)
        let capture = try #require(
            records.last {
                $0.type == .call && $0.by?.session == trajectory.sessionID
                    && $0.tool == AuditToolCall(name: "screen_capture", call: "\(captureID)")
            })
        let digest = try #require(
            records.first { $0.type == .result && $0.ref == capture.seq }?.detail["sha256"]?.string)
        let image = "images/\(digest).png"
        let captureStep = try step(captureID)
        #expect(captureStep.images.contains(image), "\(captureStep.images)")
        #expect(AuditDigest.sha256Hex(try Data(contentsOf: folder.appending(path: image))) == digest)

        // Shift changes nothing in Notepad: the hold's step shows the newest screen, the capture, marked unchanged.
        let hold = try step(holdID)
        #expect(
            hold.extra?.osmates.unchanged == true && hold.extra?.osmates.frames == nil,
            "\(String(describing: hold.extra?.osmates))")
        #expect(hold.images == [image], "\(hold.images)")
        let holdTime = try #require(latencies["hold"])
        #expect(holdTime < .milliseconds(1500), "a 100 ms hold took \(holdTime)")

        let cast = try #require(try step(execID).extra?.osmates.casts?.first, "vm_exec's cast")
        let output = try IntegrationEnvironment.asciicast(folder.appending(path: cast)).events
        #expect(output.filter { $0.code == "o" }.map(\.data).joined().contains("rec-\(marker)"))
        #expect(output.last?.data == "exit 0", "\(String(describing: output.last))")

        let images = files.filter { $0.path.contains("/images/") }
        let imageBytes = try images.reduce(0) { $0 + (try Data(contentsOf: $1).count) }
        print(
            "SF-08 Windows recording: \(images.count) screens, \(imageBytes / max(images.count, 1)) bytes a screen, "
                + "\(recording.bytes / UInt64(max(agentSteps.count, 1))) bytes a step, recording \(recording.bytes) bytes, "
                + "\(trajectory.steps.count) steps; export \(export)")
    }
}
