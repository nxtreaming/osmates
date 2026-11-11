import AVFoundation
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPlatform
import Testing

// Recordings of agents' sessions on a library Debian machine, one guest at a time: a session's screens, steps and
// program output export as an ATIF trajectory the trail anchors; OSMates takes no screen of its own while the person
// has the machine; a throwaway clone's recording outlives it; a machine that is off keeps none; agents can't reach
// recordings; with `video`, a machine whose window is never shown records an HEVC video of its display (ADR-0101). The
// suite turns recording on only for machines it makes and exports into a temporary folder.
extension IntegrationTests {
    @Suite(.serialized) struct Recording {
        let environment = IntegrationEnvironment.current

        func machine(
            _ prefix: String, recording: Bool = true, window: Bool = true, options: [String] = [],
            in environment: IntegrationEnvironment
        ) throws -> String {
            let name = "\(prefix)-\(UUID().uuidString.prefix(6).lowercased())"
            try IntegrationEnvironment.run(
                environment.cli,
                ["vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates", "--display", "1280x800"]
                    + options)
            try IntegrationEnvironment.run(
                environment.cli, ["vm", "start", name] + (window ? [] : ["--no-window"]) + ["--wait", "agent"])
            try environment.stillsTheConsole(of: name)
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
            // The client's name from its signature, as osmatesd names it, not its path.
            let runner = AgentClient(
                signature: try SystemCodeIdentity(processes: SystemProcessMonitor())
                    .signature(ofExecutable: IntegrationEnvironment.runner))
            #expect(recording.client == runner.name, "\(recording)")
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
            let frames =
                "the Shift step's frames \(String(describing: shiftStep.extra?.osmates.frames)) and images "
                + "\(shiftStep.images), the capture's frames \(String(describing: captureStep.extra?.osmates.frames)) "
                + "and images \(captureStep.images)"
            #expect(shiftStep.extra?.osmates.unchanged == true && shiftStep.extra?.osmates.frames == nil, "\(frames)")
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

        // What the app reads of a recording, read here the same way over `osmates recordings show --json`: every screen
        // held to the SHA-256 its name gives and decoded as PNG of its index size, the program's output as text without
        // an escape, and the time a recording takes to open (ADR-0107 points 11 and 12).
        @Test(.timeLimit(.minutes(15))) func readsWhatTheAppReads() async throws {
            let environment = try #require(environment)
            let name = try machine("rec-app", in: environment)
            defer { environment.remove(name) }
            let session = try MCPSession(environment: environment, machine: name)
            _ = try session.call("screen_capture", ["vm": name])
            _ = try session.call("input_actions", ["vm": name, "actions": [["action": "key", "text": "shift"]]])
            let exec = try session.call(
                "vm_exec", ["vm": name, "argv": ["/bin/sh", "-c", #"printf 'hello \033[31mred\033[0m\n'"#]])
            #expect(text(exec).contains("hello"), "\(text(exec))")
            session.close()
            let recording = try #require(try await environment.recording(of: name) { $0.closed != nil })

            let start = ContinuousClock.now
            let shown = try IntegrationEnvironment.run(
                environment.cli, ["recordings", "show", recording.id.description, "--json"])
            let took = ContinuousClock.now - start
            print("recordings show \(recording.id): \(took)")
            #expect(took < .seconds(2), "recordings show took \(took)")
            let document = try JSONDecoder().decode(TrajectoryDocument.self, from: Data(shown.utf8))
            #expect(document.steps.filter { $0.source == .agent }.count == 3, "one step per tool call")

            let index = try IntegrationEnvironment.index(of: recording)
            let reader = RecordingFileReader(files: HostFiles())
            let folder = recording.folder
            let screens = index.filter { $0.type == .screen }
            #expect(!screens.isEmpty)
            for line in screens {
                let file = try #require(line.file)
                #expect(file == RecordingFiles.screen(line.sha256 ?? ""), "the name holds the SHA-256")
                let data = try reader.screen(line, in: folder)
                #expect(
                    PNGScreen.image(from: data, width: line.width ?? 0, height: line.height ?? 0) != nil,
                    "\(file) decodes as PNG of its size")
            }
            let cast = try #require(index.first { $0.type == .cast })
            let end = index.first { $0.type == .castEnd && $0.job == cast.job }
            let read = try await reader.cast(try #require(cast.file), sha256: end?.sha256, in: folder)
            let text = try AsciicastText.render(read.data, isCut: read.isCut)
            #expect(text.lines.first == .text("hello red"), "\(text.lines)")
            for line in text.lines {
                if case .text(let words) = line {
                    #expect(!words.contains("\u{1B}"))
                }
            }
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

        // An allowlist machine's egress log lines of the session go into the export, those before and after it do not,
        // and the vm_exec step names the lines its curl logged (ADR-0101 point 17).
        @Test(.timeLimit(.minutes(15))) func copiesTheMachinesEgressLog() async throws {
            let environment = try #require(environment)
            let name = try machine(
                "rec-egress", options: ["--egress", "allowlist", "--allow", "example.com"], in: environment)
            defer { environment.remove(name) }
            let marker = Self.marker()
            let curl = { (host: String) in
                ["curl", "-sS", "-o", "/dev/null", "--max-time", "10", "https://\(host)"]
            }
            _ = try environment.exec(name, curl("before-\(marker).example.org"))
            let session = try MCPSession(environment: environment, machine: name)
            _ = try session.call("screen_capture", ["vm": name])
            let exec = try session.call(
                "vm_exec",
                [
                    "vm": name,
                    "argv": [
                        "/bin/sh", "-c",
                        "curl -sS -o /dev/null --max-time 10 https://example.com; "
                            + "curl -sS -o /dev/null --max-time 10 https://during-\(marker).example.org; sleep 1; true",
                    ],
                ])
            #expect(exec["isError"] as? Bool != true, "\(text(exec))")
            let execID = session.lastID
            session.close()
            let recording = try #require(try await environment.recording(of: name) { $0.closed != nil })
            _ = try environment.exec(name, curl("after-\(marker).example.org"))

            let folder = try environment.export(recording.id)
            defer { try? FileManager.default.removeItem(at: folder) }
            let document = try IntegrationEnvironment.trajectory(in: folder)
            let egress = try #require(document.extra?.osmates.egress, "the export's egress")
            #expect(egress.logging == .traffic && egress.file == "egress.jsonl" && egress.lines > 0, "\(egress)")
            let records = try String(contentsOf: folder.appending(path: "egress.jsonl"), encoding: .utf8)
                .split(separator: "\n").map { try EgressRecord.decode(line: Data($0.utf8)) }
            #expect(records.count == egress.lines)
            let names = Set(records.compactMap(\.name))
            #expect(names.contains("example.com") && names.contains("during-\(marker).example.org"), "\(names)")
            #expect(
                !names.contains("before-\(marker).example.org") && !names.contains("after-\(marker).example.org"),
                "only the session's lines: \(names)")
            #expect(records.contains { $0.name == "during-\(marker).example.org" && $0.decision == .refused })
            let step = try #require(
                document.steps.first { $0.toolCalls?.first?.toolCallID == "\(execID)" }, "vm_exec's step")
            let ranges = try #require(step.extra?.osmates.egress, "vm_exec's lines")
            // The worker logs within milliseconds, and the script waits a second before its reply.
            let stepNames = Set(
                records.enumerated().filter { line in ranges.contains { ($0.first...$0.last).contains(line.offset + 1) }
                }
                .compactMap(\.element.name))
            #expect(stepNames.contains("during-\(marker).example.org"), "\(ranges): \(stepNames)")
        }

        // An open Virtualization.framework machine on NAT runs outside the filter: its export says OSMates saw none
        // of its network instead of giving an empty file (ADR-0086 decision 1, ADR-0101 point 17).
        @Test(.timeLimit(.minutes(15))) func saysAMachineOnTheFrameworksNATKeepsNoEgressLog() async throws {
            let environment = try #require(environment)
            let name = try machine("rec-nat", in: environment)
            defer { environment.remove(name) }
            let session = try MCPSession(environment: environment, machine: name)
            _ = try session.call("screen_capture", ["vm": name])
            _ = try session.call(
                "vm_exec",
                ["vm": name, "argv": ["curl", "-sS", "-o", "/dev/null", "--max-time", "10", "https://example.com"]])
            session.close()
            let recording = try #require(try await environment.recording(of: name) { $0.closed != nil })
            let folder = try environment.export(recording.id)
            defer { try? FileManager.default.removeItem(at: folder) }
            let document = try IntegrationEnvironment.trajectory(in: folder)
            #expect(document.extra?.osmates.egress == TrajectoryEgress(logging: .unseen, file: nil, lines: 0))
            #expect(document.steps.first?.message.contains("OSMates saw none of \(name)'s network") == true)
            #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "egress.jsonl").path))
        }

        @Test(.timeLimit(.minutes(20))) func keepsAThrowawayClonesRecording() async throws {
            let environment = try #require(environment)
            let name = try machine("rec-source", recording: false, in: environment)
            defer { environment.remove(name) }
            // `vm stop` returns at once, and a stopping machine is not cloned.
            try await environment.stopsAndWaits(name)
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

        // Compare a typed key's call time with recording off and on, a 100 ms hold, a lease's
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
            let shiftHold: [String: Any] = [
                "vm": name, "actions": [["action": "hold_key", "text": "shift", "duration": 0.1]],
            ]
            let leaseOff = try timed(off, "input_actions", key)
            let typedOff = try (0..<50).map { _ in try timed(off, "input_actions", key) }
            let holdOff = try timed(off, "input_actions", shiftHold)
            off.close()
            try await Task.sleep(for: .seconds(1))
            try environment.run(environment.cli, "vm", "set", name, "--record", "on")
            let on = try MCPSession(environment: environment, machine: name)
            let leaseOn = try timed(on, "input_actions", key)
            let typedOn = try (0..<50).map { _ in try timed(on, "input_actions", key) }
            let holdOn = try timed(on, "input_actions", shiftHold)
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
                "Recording measure (Debian, cursor blink off): typed key off p50 \(Self.percentile(typedOff, 50)) "
                    + "p95 \(Self.percentile(typedOff, 95)), on p50 \(Self.percentile(typedOn, 50)) "
                    + "p95 \(Self.percentile(typedOn, 95)); lease's first change off \(leaseOff), on \(leaseOn); "
                    + "100 ms hold off \(holdOff), on \(holdOn); \(images.count) screens, "
                    + "\(imageBytes / max(images.count, 1)) bytes a screen, "
                    + "\(recording.bytes / UInt64(max(steps, 1))) bytes a step, recording \(recording.bytes) bytes; "
                    + "export \(export)")
            // A hold that changes nothing waits up to a second for the screen either way: what recording adds is
            // the difference.
            #expect(holdOn < holdOff + .seconds(2), "a 100 ms hold took \(holdOff) off and \(holdOn) on")
            #expect(Self.percentile(typedOn, 95) < Self.percentile(typedOff, 95) + .seconds(2), "bounded by 2 s")
        }

        static func percentile(_ values: [Duration], _ percent: Int) -> Duration {
            let sorted = values.sorted()
            guard !sorted.isEmpty else { return .zero }
            return sorted[min(sorted.count - 1, (sorted.count * percent) / 100)]
        }

        // macOS never shows the machine's window, so the video's frames come from a capture a second, each on a
        // change the agent's typing made, on the hardware encoder; the export names the file (ADR-0101 point 13).
        @Test(.timeLimit(.minutes(15))) func recordsVideoWithoutAWindow() async throws {
            let environment = try #require(environment)
            let name = try machine("rec-video", recording: false, window: false, in: environment)
            defer { environment.remove(name) }
            try environment.run(environment.cli, "vm", "set", name, "--record", "video")
            #expect(
                try environment.run(environment.cli, "vm", "info", name).contains(
                    "Recording: screens, output and video,"))
            let session = try MCPSession(environment: environment, machine: name)
            for index in 0..<6 {
                let typed = try session.call("type_text", ["vm": name, "text": "video-\(index) "])
                #expect(typed["isError"] as? Bool != true, "\(text(typed))")
                try await Task.sleep(for: .seconds(2))
            }
            session.close()

            let recording = try #require(try await environment.recording(of: name) { $0.closed != nil })
            let index = try IntegrationEnvironment.index(of: recording)
            let end = try #require(index.first { $0.type == .videoEnd }, "the video's end: \(index)")
            #expect(end.end == "closed" && (end.frames ?? 0) >= 3, "frames that follow the typing: \(end)")
            #expect(end.width == 1280 && end.height == 800 && end.sha256 != nil)
            let written = try FileManager.default.attributesOfItem(
                atPath: recording.folder.appending(path: "video-1.mp4").path(percentEncoded: false))
            #expect(
                (written[.posixPermissions] as? NSNumber)?.intValue == 0o600, "the worker's file is the owner's only")
            let folder = try environment.export(recording.id)
            defer { try? FileManager.default.removeItem(at: folder) }
            #expect(try IntegrationEnvironment.trajectory(in: folder).extra?.osmates.videos == ["video/video-1.mp4"])
            let video = try await IntegrationEnvironment.video(folder.appending(path: "video/video-1.mp4"))
            #expect(video.codec == kCMVideoCodecType_HEVC, "hvc1, which only the hardware encoder writes here")
            #expect(video.size == CGSize(width: 1280, height: 800) && video.frames == end.frames, "\(video)")
            #expect(abs(video.duration - (end.duration ?? 0)) < 0.5, "\(video), \(end)")
        }

        // Compare the worker's CPU time and largest footprint while an agent types
        // for OSMATES_VIDEO_MEASURE_SECONDS (600 by default) with screens only and then with video, the window never
        // shown, and the video's bytes a minute.
        @Test(.timeLimit(.minutes(30))) func measuresTheWorkerWithVideoWithoutAWindow() async throws {
            let environment = try #require(environment)
            let seconds = ProcessInfo.processInfo.environment["OSMATES_VIDEO_MEASURE_SECONDS"].flatMap(Int.init) ?? 600
            let name = try machine("rec-video-measure", recording: false, window: false, in: environment)
            defer { environment.remove(name) }
            let worker = try #require(try environment.info(of: name).status.workerProcessIdentifier)
            let screens = try await environment.typesMeasuringTheWorker(
                name, worker: worker, record: "on", word: "m", for: seconds)
            let first = try #require(try await environment.recording(of: name) { $0.closed != nil })
            let video = try await environment.typesMeasuringTheWorker(
                name, worker: worker, record: "video", word: "m", for: seconds)
            let recording = try #require(
                try await environment.recording(of: name) { $0.closed != nil && $0.id != first.id })
            let end = try #require(try IntegrationEnvironment.index(of: recording).first { $0.type == .videoEnd })
            let minutes = max((end.duration ?? 0) / 60, 1 / 60)
            print(
                "Recording video measure (Debian, no window, \(seconds) s each): worker CPU screens \(screens.cpu), video "
                    + "\(video.cpu); largest footprint screens \(screens.footprint), video \(video.footprint) bytes; "
                    + "video \(end.bytes ?? 0) bytes, \(end.frames ?? 0) frames, \(end.duration ?? 0) s, "
                    + "\(Int(Double(end.bytes ?? 0) / minutes)) bytes a minute")
            #expect(end.frames ?? 0 > 0 && end.end == "closed", "\(end)")
        }

        @Test(.timeLimit(.minutes(10))) func keepsRecordingsAwayFromAgents() async throws {
            let environment = try #require(environment)
            let name = try machine("rec-reach", in: environment)
            defer { environment.remove(name) }
            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }
            let tools = try session.toolNames()
            let expected = try IntegrationEnvironment.reference.get().tools
            #expect(
                tools.count == expected.count && Set(tools) == expected && !tools.contains { $0.contains("record") },
                "\(tools)")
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
        let decoder = PublishedJSON.decoder()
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
        let decoder = PublishedJSON.decoder()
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

    static func index(of recording: RecordingSummary) throws -> [RecordingIndexLine] {
        try String(contentsOf: recording.folder.appending(path: RecordingFiles.index), encoding: .utf8)
            .split(separator: "\n").compactMap { try? RecordingIndexLine.parse(Data($0.utf8)) }
    }

    // A video's codec, size, frames and duration as AVFoundation reads them.
    static func video(_ file: URL) async throws -> (codec: FourCharCode?, size: CGSize, frames: Int, duration: Double) {
        let asset = AVURLAsset(url: file)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first, "\(file.lastPathComponent)")
        let (descriptions, size) = try await track.load(.formatDescriptions, .naturalSize)
        let reader = try AVAssetReader(asset: asset)
        let provider = reader.outputProvider(for: AVAssetReaderTrackOutput(track: track, outputSettings: nil))
        try reader.start()
        var frames = 0
        while let sample = try await provider.next() {
            frames += sample.sampleCount
        }
        return (
            descriptions.first.map(CMFormatDescriptionGetMediaSubType), size, frames,
            try await asset.load(.duration).seconds
        )
    }

    // A session that types `word` and a number every 2 seconds for `seconds` with recording set to `setting`, after
    // `prepare`; the worker's processor time over it, and its largest footprint.
    func typesMeasuringTheWorker(
        _ machine: String, worker: Int32, record setting: String, word: String, for seconds: Int,
        prepare: (MCPSession) throws -> Void = { _ in }
    ) async throws -> (cpu: Duration, footprint: UInt64) {
        try run(cli, "vm", "set", machine, "--record", setting)
        let session = try MCPSession(environment: self, machine: machine)
        defer { session.close() }
        try prepare(session)
        let before = try Self.usage(of: worker)
        var footprint = before.footprint
        let started = ContinuousClock.now
        var index = 0
        while ContinuousClock.now - started < .seconds(seconds) {
            let typed = try session.call("type_text", ["vm": machine, "text": "\(word)\(index) "])
            #expect(typed["isError"] as? Bool != true, "\(MCPSession.text(of: typed))")
            index += 1
            footprint = max(footprint, try Self.usage(of: worker).footprint)
            try await Task.sleep(for: .seconds(2))
        }
        let after = try Self.usage(of: worker)
        return (after.cpu - before.cpu, footprint)
    }

    // A process's processor time and its footprint, the ledger Activity Monitor shows.
    static func usage(of pid: Int32) throws -> (cpu: Duration, footprint: UInt64) {
        var information = rusage_info_v6()
        let result = withUnsafeMutablePointer(to: &information) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM) }
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let ticks = information.ri_user_time + information.ri_system_time
        let nanoseconds = ticks * UInt64(timebase.numer) / UInt64(max(timebase.denom, 1))
        return (.nanoseconds(Int64(nanoseconds)), information.ri_phys_footprint)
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
