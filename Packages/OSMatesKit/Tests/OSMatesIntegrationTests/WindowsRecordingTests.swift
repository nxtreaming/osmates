import AVFoundation
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPlatform
import Testing

// An agent's session on the clone with recording on, Notepad driven through MCP, and its export; then with
// `--record video`, typing into Notepad as a video of the display, with the worker's CPU time and footprint without and
// with it (ADR-0101 point 13).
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

    // Notepad's document in a listing of the whole screen, whichever window has the focus: what screen_elements gives
    // of the window whose app is Notepad.exe, up to the next window (WindowsAccessibilityTests reads it the same way).
    static func notepadDocument(in listing: [String: Any]) -> [String: Any]? {
        let elements =
            ((listing["structuredContent"] as? [String: Any])?["elements"] as? [String: Any])?["guestData"]
            as? [[String: Any]] ?? []
        let isWindow = { (element: [String: Any]) in element["depth"] as? Int == 0 }
        guard
            let start = elements.firstIndex(where: {
                isWindow($0) && ($0["app"] as? String)?.caseInsensitiveCompare("Notepad.exe") == .orderedSame
            })
        else { return nil }
        let end = elements[(start + 1)...].firstIndex(where: isWindow) ?? elements.endIndex
        return elements[(start + 1)..<end].first { $0["role"] as? String == "document" }
    }

    // What a listing without Notepad's document said: its text, whether it was an error, and how far the walk got.
    static func describe(_ listing: [String: Any]?) -> String {
        guard let listing else { return "no listing" }
        let structured = listing["structuredContent"] as? [String: Any]
        let counts = ["truncated", "walked", "listed"].map { key in
            "\(key) \(structured?[key].map { "\($0)" } ?? "none")"
        }
        return "isError \(listing["isError"] as? Bool ?? false), \(counts.joined(separator: ", ")): "
            + MCPSession.text(of: listing)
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
        // The whole screen: the steps before may leave another window in front, as Start or the search box.
        var document: [String: Any]?
        var last: [String: Any]?
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                last = try session.call("screen_elements", ["vm": name, "scope": "screen"])
                document = last.flatMap(Self.notepadDocument(in:))
                return document != nil
            }, "Notepad's document: \(Self.describe(last))")
        let ref = try #require(document?["ref"] as? String)
        _ = try call("element_action", ["vm": name, "ref": ref, "action": "focus"])
        // Compare key latency with recording off and on to measure the recording cost.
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
            "Recording measure (Windows): typed key off p50 \(IntegrationTests.Recording.percentile(off, 50)) p95 "
                + "\(IntegrationTests.Recording.percentile(off, 95)), on p50 "
                + "\(IntegrationTests.Recording.percentile(on, 50)) p95 \(IntegrationTests.Recording.percentile(on, 95))"
        )
        // The tree is read before the typing, so it holds no typed text.
        let listing = try call("screen_elements", ["vm": name, "scope": "screen"])
        let elementsID = session.lastID
        let again = try #require(
            Self.notepadDocument(in: listing)?["ref"] as? String, "Notepad's document: \(Self.describe(listing))")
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
        print("Windows recording step latencies: \(latencies.mapValues { "\($0)" })")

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

        try await readsWhatTheAppReads(recording, environment: environment, tree: try step(elementsID))

        let images = files.filter { $0.path.contains("/images/") }
        let imageBytes = try images.reduce(0) { $0 + (try Data(contentsOf: $1).count) }
        print(
            "Windows recording: \(images.count) screens, \(imageBytes / max(images.count, 1)) bytes a screen, "
                + "\(recording.bytes / UInt64(max(agentSteps.count, 1))) bytes a step, recording \(recording.bytes) bytes, "
                + "\(trajectory.steps.count) steps; export \(export)")
        try await recordsTheSessionsVideo(run)
        try await recordsTheSessionsEgressLog(run)
    }

    // With an allowlist, which the engine's filter applies at once, the export has the egress lines of the session and
    // none from before or after it, and the vm_exec step names its own (ADR-0101 point 17).
    func recordsTheSessionsEgressLog(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        let status = try JSONDecoder().decode(
            EgressStatus.self,
            from: Data(try IntegrationEnvironment.run(environment.cli, ["vm", "egress", name, "--json"]).utf8))
        guard status.policy.mode == .open else {
            Issue.record(
                "the clone's network access is \(status.policy.mode.rawValue), not open: the check needs a fresh clone")
            return
        }
        try environment.run(environment.cli, "vm", "egress", name, "--mode", "allowlist", "--allow", "example.com")
        defer { _ = try? environment.run(environment.cli, "vm", "egress", name, "--mode", "open") }
        try environment.run(environment.cli, "vm", "set", name, "--record", "on")
        let marker = IntegrationTests.Recording.marker()
        let curl = { (host: String) in
            ["curl.exe", "-s", "-o", "NUL", "--max-time", "10", "https://\(host)"]
        }
        _ = try environment.exec(name, curl("before-\(marker).example.org"))
        let earlier = try environment.recordings(of: name).last?.id
        let session = try MCPSession(environment: environment, machine: name)
        _ = try session.call("screen_capture", ["vm": name])
        _ = try session.call("vm_exec", ["vm": name, "argv": curl("example.com")])
        // The worker logs within milliseconds, and the step's copy is at its end: the call waits a second after curl.
        _ = try session.call(
            "vm_exec",
            [
                "vm": name,
                "argv": [
                    "cmd.exe", "/c",
                    "curl.exe -s -o NUL --max-time 10 https://during-\(marker).example.org & ping -n 2 127.0.0.1 >NUL",
                ],
            ])
        let execID = session.lastID
        session.close()
        let recording = try #require(
            try await environment.recording(of: name) { $0.closed != nil && $0.id != earlier }, "the egress session")
        _ = try environment.exec(name, curl("after-\(marker).example.org"))

        let folder = try environment.export(recording.id)
        defer { try? FileManager.default.removeItem(at: folder) }
        let document = try IntegrationEnvironment.trajectory(in: folder)
        let egress = try #require(document.extra?.osmates.egress, "the export's egress")
        #expect(egress.logging == .traffic && egress.file == "egress.jsonl", "\(egress)")
        let records = try String(contentsOf: folder.appending(path: "egress.jsonl"), encoding: .utf8)
            .split(separator: "\n").map { try EgressRecord.decode(line: Data($0.utf8)) }
        #expect(records.count == egress.lines)
        let names = Set(records.compactMap(\.name))
        #expect(names.contains("example.com") && names.contains("during-\(marker).example.org"), "\(names)")
        #expect(
            !names.contains("before-\(marker).example.org") && !names.contains("after-\(marker).example.org"),
            "only the session's lines: \(names)")
        let step = try #require(
            document.steps.first { $0.toolCalls?.first?.toolCallID == "\(execID)" }, "the refused curl's step")
        let ranges = try #require(step.extra?.osmates.egress, "its lines")
        let stepNames = Set(
            records.enumerated().filter { line in ranges.contains { ($0.first...$0.last).contains(line.offset + 1) } }
                .compactMap(\.element.name))
        #expect(stepNames.contains("during-\(marker).example.org"), "\(ranges): \(stepNames)")
    }

    // The app's reading path over `osmates recordings show --json`: every screen held to its SHA-256 and decoded as PNG
    // of its index size, and the tree the agent read decoded with its elements and every string escaped (ADR-0107
    // point 12).
    func readsWhatTheAppReads(
        _ recording: RecordingSummary, environment: IntegrationEnvironment, tree step: TrajectoryStep
    ) async throws {
        let started = ContinuousClock.now
        let shown = try IntegrationEnvironment.run(
            environment.cli, ["recordings", "show", recording.id.description, "--json"])
        let took = ContinuousClock.now - started
        print("Windows recordings show \(recording.id): \(took)")
        #expect(took < .seconds(2), "recordings show took \(took)")
        let document = try JSONDecoder().decode(TrajectoryDocument.self, from: Data(shown.utf8))
        #expect(!document.steps.isEmpty)
        let index = try IntegrationEnvironment.index(of: recording)
        let reader = RecordingFileReader(files: HostFiles())
        for line in index where line.type == .screen {
            let data = try reader.screen(line, in: recording.folder)
            #expect(
                PNGScreen.image(from: data, width: line.width ?? 0, height: line.height ?? 0) != nil,
                "\(line.file ?? "") decodes as PNG of its size")
        }
        let treeFile = try #require(step.extra?.osmates.trees?.first)
        let treeLine = try #require(index.first { $0.type == .tree && treeFile.hasSuffix($0.file ?? "-") })
        let tree = try JSONDecoder().decode(
            AccessibilityTree.self, from: try reader.tree(treeLine, in: recording.folder))
        try tree.validateOutline()
        let escaped = tree.escaped()
        #expect(!escaped.elements.isEmpty)
        for element in escaped.elements {
            let fields: [String?] = [
                element.name, element.native, element.identifier, element.value, element.app, element.ref,
            ]
            for field in fields.compactMap(\.self) {
                #expect(
                    !field.unicodeScalars.contains {
                        $0.properties.isBidiControl || $0.properties.generalCategory == .control
                    }, "\(field)")
            }
        }
    }

    // With Notepad still in front, a session types for OSMATES_VIDEO_MEASURE_SECONDS (60 by default) with screens only
    // and another with video. The engine's video is HEVC at the display's size, a sample a frame, as long as the lease.
    func recordsTheSessionsVideo(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        let seconds = ProcessInfo.processInfo.environment["OSMATES_VIDEO_MEASURE_SECONDS"].flatMap(Int.init) ?? 60
        let worker = try #require(try environment.info(of: name).status.workerProcessIdentifier)
        func focus(_ session: MCPSession) throws {
            let listing = try session.call("screen_elements", ["vm": name])
            let elements =
                ((listing["structuredContent"] as? [String: Any])?["elements"] as? [String: Any])?["guestData"]
                as? [[String: Any]] ?? []
            let ref = try #require(
                elements.first { $0["role"] as? String == "document" }?["ref"] as? String, "Notepad's document")
            let focused = try session.call("element_action", ["vm": name, "ref": ref, "action": "focus"])
            #expect(focused["isError"] as? Bool != true, "\(MCPSession.text(of: focused))")
        }
        let earlier = try environment.recordings(of: name).last?.id
        let screens = try await environment.typesMeasuringTheWorker(
            name, worker: worker, record: "on", word: "v", for: seconds, prepare: focus)
        let first = try #require(
            try await environment.recording(of: name) { $0.closed != nil && $0.id != earlier }, "screens only")
        let video = try await environment.typesMeasuringTheWorker(
            name, worker: worker, record: "video", word: "v", for: seconds, prepare: focus)
        let recording = try #require(
            try await environment.recording(of: name) { $0.closed != nil && $0.id != first.id }, "with video")

        let index = try IntegrationEnvironment.index(of: recording)
        let end = try #require(index.first { $0.type == .videoEnd }, "the video's end: \(index)")
        #expect(end.file == "video-1.mp4" && end.end == "closed" && (end.frames ?? 0) > 0, "\(end)")
        let screen = try #require(index.first { $0.type == .screen }, "the recording's first screen")
        let folder = try environment.export(recording.id)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(try IntegrationEnvironment.trajectory(in: folder).extra?.osmates.videos == ["video/video-1.mp4"])
        let file = try await IntegrationEnvironment.video(folder.appending(path: "video/video-1.mp4"))
        #expect(file.codec == kCMVideoCodecType_HEVC, "hvc1, which only the hardware encoder writes here")
        #expect(
            file.size == CGSize(width: screen.width ?? 0, height: screen.height ?? 0),
            "\(file), the first screen \(String(describing: screen.width)) x \(String(describing: screen.height))")
        #expect(file.frames == end.frames, "\(file), \(end)")

        // The video session's lease from the trail: the first start after the session's first call, and its end. The
        // recording opens on that call, before the lease, when `focus` reads the tree first.
        let records = try environment.auditRecords(of: name)
        let opened = try #require(
            records.first { $0.op == "recordingOpened" && $0.detail["recording"]?.string == recording.id.description })
        let session = try #require(opened.detail["session"]?.string, "the recording's session")
        let call = try #require(
            records.first { $0.type == .call && $0.by?.session == session }, "the first call of \(session)")
        let started = try #require(
            records.first { $0.type == .event && $0.op == "controlStarted" && $0.seq > call.seq },
            "the lease of \(session)")
        var ended: AuditRecord?
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                ended = try environment.auditRecords(of: name).first {
                    $0.type == .event && $0.op == "controlEnded" && $0.seq > started.seq
                }
                return ended != nil
            }, "the lease's end")
        let lease = try #require(ended?.date).timeIntervalSince(try #require(started.date))
        #expect(abs(file.duration - lease) < 2, "the video lasts \(file.duration) s, the lease \(lease) s")

        let minutes = max((end.duration ?? 0) / 60, 1 / 60)
        print(
            "Recording video measure (Windows, \(seconds) s each): worker CPU screens \(screens.cpu), video \(video.cpu); "
                + "largest footprint screens \(screens.footprint), video \(video.footprint) bytes; video "
                + "\(end.bytes ?? 0) bytes, \(end.frames ?? 0) frames, \(end.duration ?? 0) s, "
                + "\(Int(Double(end.bytes ?? 0) / minutes)) bytes a minute; lease \(lease) s")
    }
}
