import Foundation
import OSMatesAPI
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesMCP

// `osmates agent`'s commands send their tool the arguments an MCP client would, and print what the tool returns: its
// structured content with --json, MCP's error object on a failure (ADR-0143).
@Suite(.timeLimit(.minutes(1))) struct AgentCommandLineTests {
    typealias Line = AgentCommandLine

    struct Row: Sendable {
        var command: String
        var tool: String
        var arguments: [String: JSONValue]
        var expected: JSONValue
    }

    static let vm = "alpine"

    // Written by hand, one row a command: what each command line sends.
    static func rows() throws -> [Row] {
        let input = Line.Input()
        return [
            Row(
                command: "screenshot alpine --max-long-edge 512", tool: "screen_capture",
                arguments: try Line.screenshot(
                    vm, region: [], coordinates: Line.Coordinates(), image: Line.Image(maxLongEdge: 512)),
                expected: ["vm": "alpine", "max_long_edge": 512]),
            Row(
                command: "screenshot alpine --region 0 0 512 384 --format png --coordinate-space display",
                tool: "screen_capture",
                arguments: try Line.screenshot(
                    vm, region: [0, 0, 512, 384], coordinates: Line.Coordinates(space: "display"),
                    image: Line.Image(format: "png")),
                expected: ["vm": "alpine", "region": [0, 0, 512, 384], "format": "png", "coordinate_space": "display"]),
            Row(
                command: "wait alpine --until stable --timeout-seconds 1", tool: "screen_wait",
                arguments: Line.wait(
                    vm, until: "stable", sinceFrame: nil, quietMS: nil, timeoutSeconds: 1, screenshot: false,
                    image: Line.Image()),
                expected: ["vm": "alpine", "until": "stable", "timeout_seconds": 1, "screenshot": false]),
            Row(
                command:
                    "wait alpine --until stable --quiet-ms 50 --timeout-seconds 1 --screenshot --max-long-edge 256",
                tool: "screen_wait",
                arguments: Line.wait(
                    vm, until: "stable", sinceFrame: nil, quietMS: 50, timeoutSeconds: 1, screenshot: true,
                    image: Line.Image(maxLongEdge: 256)),
                expected: [
                    "vm": "alpine", "until": "stable", "quiet_ms": 50, "timeout_seconds": 1, "screenshot": true,
                    "max_long_edge": 256,
                ]),
            Row(
                command: "text alpine --min-confidence 0.5 --coordinate-space screenshot --screenshot-width 512",
                tool: "screen_text",
                arguments: try Line.text(
                    vm, region: [], coordinates: Line.Coordinates(space: "screenshot", screenshotWidth: 512),
                    minConfidence: 0.5),
                expected: [
                    "vm": "alpine", "min_confidence": 0.5, "coordinate_space": "screenshot", "screenshot_width": 512,
                ]),
            Row(
                command: "elements alpine --scope screen --max-depth 3 --include-offscreen", tool: "screen_elements",
                arguments: Line.elements(
                    vm, scope: "screen", ref: nil, maxDepth: 3, maxElements: nil, includeOffscreen: true, mode: nil,
                    since: nil, coordinates: Line.Coordinates(), timeoutSeconds: nil),
                expected: ["vm": "alpine", "scope": "screen", "max_depth": 3, "include_offscreen": true]),
            Row(
                command: "elements alpine --mode skeleton --max-depth 2", tool: "screen_elements",
                arguments: Line.elements(
                    vm, scope: nil, ref: nil, maxDepth: 2, maxElements: nil, includeOffscreen: false,
                    mode: "skeleton", since: nil, coordinates: Line.Coordinates(), timeoutSeconds: nil),
                expected: ["vm": "alpine", "mode": "skeleton", "max_depth": 2]),
            Row(
                command: "elements alpine --since 3f9a0c21", tool: "screen_elements",
                arguments: Line.elements(
                    vm, scope: nil, ref: nil, maxDepth: nil, maxElements: nil, includeOffscreen: false, mode: nil,
                    since: "3f9a0c21", coordinates: Line.Coordinates(), timeoutSeconds: nil),
                expected: ["vm": "alpine", "since": "3f9a0c21"]),
            Row(
                command: "act alpine kq1 set_value --value 42", tool: "element_action",
                arguments: Line.act(
                    vm, ref: "kq1", action: "set_value", value: "42", coordinates: Line.Coordinates(),
                    timeoutSeconds: nil),
                expected: ["vm": "alpine", "ref": "kq1", "action": "set_value", "value": "42"]),
            Row(
                command: "click alpine 10 20", tool: "input_actions",
                arguments: try Line.click(vm, x: 10, y: 20, button: nil, count: 1, holding: nil, input: input),
                expected: ["vm": "alpine", "actions": [["action": "click", "coordinate": [10, 20]]]]),
            Row(
                command: "click alpine 10 20 --button right --count 2 --holding shift", tool: "input_actions",
                arguments: try Line.click(vm, x: 10, y: 20, button: "right", count: 2, holding: "shift", input: input),
                expected: [
                    "vm": "alpine",
                    "actions": [
                        ["action": "double_click", "coordinate": [10, 20], "button": "right", "keys": ["shift"]]
                    ],
                ]),
            Row(
                command: "move alpine 30 40 --frame-id 5e0c9b21-1", tool: "input_actions",
                arguments: Line.move(vm, x: 30, y: 40, holding: nil, input: Line.Input(frameID: "5e0c9b21-1")),
                expected: [
                    "vm": "alpine", "actions": [["action": "mouse_move", "coordinate": [30, 40]]],
                    "frame_id": "5e0c9b21-1",
                ]),
            Row(
                command: "drag alpine 1 2 3 4 5 6 --holding ctrl+alt", tool: "input_actions",
                arguments: try Line.drag(vm, points: [1, 2, 3, 4, 5, 6], holding: "ctrl+alt", input: input),
                expected: [
                    "vm": "alpine",
                    "actions": [
                        [
                            "action": "left_click_drag",
                            "path": [["x": 1, "y": 2], ["x": 3, "y": 4], ["x": 5, "y": 6]],
                            "keys": ["ctrl", "alt"],
                        ]
                    ],
                ]),
            Row(
                command: "scroll alpine 50 60 --dy -2", tool: "input_actions",
                arguments: Line.scroll(vm, x: 50, y: 60, dx: 0, dy: -2, holding: nil, input: input),
                expected: [
                    "vm": "alpine",
                    "actions": [["action": "scroll", "coordinate": [50, 60], "scroll_x": 0, "scroll_y": -200]],
                ]),
            Row(
                command: "key alpine ctrl+s --repeating 2", tool: "input_actions",
                arguments: try Line.key(vm, keys: ["ctrl+s"], repeating: 2, input: input),
                expected: ["vm": "alpine", "actions": [["action": "key", "text": "ctrl+s", "repeat": 2]]]),
            Row(
                command: #"actions alpine '[{"action": "wait", "duration": 0}]' --screenshot-after"#,
                tool: "input_actions",
                arguments: Line.actions(
                    vm, try Line.list(#"[{"action": "wait", "duration": 0}]"#),
                    input: Line.Input(screenshotAfter: true)),
                expected: [
                    "vm": "alpine", "actions": [["action": "wait", "duration": 0]], "screenshot_after": true,
                ]),
            Row(
                command: "type alpine hello --submit", tool: "type_text",
                arguments: Line.type(vm, text: "hello", method: nil, submit: true),
                expected: ["vm": "alpine", "text": "hello", "submit": true]),
            Row(
                command: "clipboard write alpine --text hi", tool: "vm_write_clipboard",
                arguments: try Line.writeClipboard(vm, text: "hi", image: nil),
                expected: ["vm": "alpine", "text": "hi"]),
            Row(
                command: "clipboard read alpine --part text", tool: "vm_read_clipboard",
                arguments: Line.readClipboard(vm, part: "text", image: Line.Image()),
                expected: ["vm": "alpine", "part": "text"]),
            Row(
                command: "resize alpine 1280x800", tool: "vm_resize",
                arguments: try Line.resize(vm, size: "1280x800", scale: nil),
                expected: ["vm": "alpine", "width": 1280, "height": 800]),
            Row(
                command: "sign-in alpine --locked", tool: "vm_sign_in", arguments: Line.signIn(vm, locked: true),
                expected: ["vm": "alpine", "locked": true]),
        ]
    }

    @Test func everyTypedCommandBuildsItsToolsArguments() throws {
        let rows = try Self.rows()
        for row in rows {
            #expect(JSONValue.object(row.arguments) == row.expected, "\(row.command)")
        }
        #expect(Set(rows.map(\.tool)) == Set(VirtualMachineToolbox.computerUseTools))
    }

    @Test func theCommandLineRefusesWhatNoToolTakes() {
        #expect(throws: Line.Problem.self) {
            try Line.click(Self.vm, x: 1, y: 1, button: nil, count: 4, holding: nil, input: Line.Input())
        }
        #expect(throws: Line.Problem.self) {
            try Line.drag(Self.vm, points: [1, 2, 3], holding: nil, input: Line.Input())
        }
        for size in ["1280", "+1280x800", "1280x-0", "1280x+800"] {
            #expect(throws: Line.Problem.self, "\(size)") { try Line.resize(Self.vm, size: size, scale: nil) }
        }
        #expect(throws: Line.Problem.self) {
            try Line.screenshot(Self.vm, region: [1, 2], coordinates: Line.Coordinates(), image: Line.Image())
        }
        #expect(throws: Line.Problem.self) { try Line.writeClipboard(Self.vm, text: nil, image: nil) }
        #expect(throws: Line.Problem.self) { try Line.object("[1]") }
        #expect(throws: Line.Problem.self) { try Line.list(#"{"action": "key"}"#) }
    }

    // What `-` reads: the whole of standard input, new lines and all.
    @Test func callReadsItsArgumentsFromStandardInput() throws {
        let pipe = Pipe()
        pipe.fileHandleForWriting.write(Data("{\n  \"vm\": \"alpine\",\n  \"include_stopped\": true\n}\n".utf8))
        try pipe.fileHandleForWriting.close()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)

        #expect(try Line.object(text) == ["vm": "alpine", "include_stopped": true])
        #expect(try Line.list(" [ ]\n") == [])
    }

    // Two fakes in one state: the command's output with --json, and MCP's tools/call of the row's JSON.
    @Test func theJSONIsTheStructuredContent() async throws {
        let command = try await Machine()
        let mcp = try await Machine()
        command.control.guest.copyInGuest(ClipboardContent(text: "Xin chào"))
        mcp.control.guest.copyInGuest(ClipboardContent(text: "Xin chào"))

        for row in try Self.rows() {
            let output = await command.run.run(row.tool, arguments: row.arguments, json: true)
            let served = try await mcp.harness.callTool(row.tool, row.expected)
            let hasImage = served["content"]?.arrayValue?.contains { $0["type"] == "image" } ?? false
            var expected = served["structuredContent"]
            if hasImage {
                guard
                    case .result(let result) = await mcp.toolbox.call(
                        row.tool, arguments: row.arguments, context: MCPCallContext())
                else { throw CancellationError() }
                expected = result.structuredContent
            }
            Self.compare(output, with: expected, isError: served["isError"] == true, row.command)
        }
    }

    struct Call: Sendable {
        var tool: String
        var arguments: [String: JSONValue]
        var succeeds: Bool
    }

    // Written by hand, one row a tool, in an order that keeps alpine running until vm_stop. The rows that fail do so
    // before anything starts, so that no job's id differs between the two fakes.
    static let calls: [Call] = [
        Call(tool: "vm_list", arguments: [:], succeeds: true),
        Call(tool: "vm_info", arguments: ["vm": "alpine"], succeeds: true),
        Call(tool: "vm_events", arguments: ["vm": "alpine"], succeeds: true),
        Call(tool: "vm_logs", arguments: ["vm": "alpine"], succeeds: true),
        Call(tool: "screen_capture", arguments: ["vm": "alpine"], succeeds: true),
        Call(
            tool: "screen_wait",
            arguments: ["vm": "alpine", "until": "stable", "timeout_seconds": 1, "screenshot": false],
            succeeds: true),
        Call(tool: "screen_text", arguments: ["vm": "alpine"], succeeds: true),
        Call(
            tool: "input_actions",
            arguments: ["vm": "alpine", "actions": [["action": "mouse_move", "coordinate": [1, 2]]]],
            succeeds: true),
        Call(tool: "type_text", arguments: ["vm": "alpine", "text": "hi"], succeeds: true),
        Call(tool: "vm_write_clipboard", arguments: ["vm": "alpine", "text": "Xin chào"], succeeds: true),
        Call(tool: "vm_read_clipboard", arguments: ["vm": "alpine", "part": "text"], succeeds: true),
        Call(tool: "vm_resize", arguments: ["vm": "alpine", "width": 1280, "height": 800], succeeds: true),
        // Only a Windows machine on the engine shows its apps alone.
        Call(tool: "vm_apps_only", arguments: ["vm": "alpine", "on": true], succeeds: false),
        // A Linux machine has no tree of controls.
        Call(tool: "screen_elements", arguments: ["vm": "alpine"], succeeds: false),
        Call(tool: "element_action", arguments: ["vm": "alpine", "ref": "kq1", "action": "press"], succeeds: false),
        Call(tool: "vm_sign_in", arguments: ["vm": "alpine"], succeeds: false),
        Call(
            tool: "vm_forward", arguments: ["vm": "alpine", "add": [["host_port": 0, "guest_port": 22]]],
            succeeds: false),
        // alpine runs from a spec file, outside the library.
        Call(tool: "vm_snapshots", arguments: ["vm": "alpine"], succeeds: false),
        Call(tool: "vm_snapshot", arguments: ["vm": "alpine", "name": "before"], succeeds: false),
        Call(tool: "vm_clone", arguments: ["vm": "alpine", "name": "copy"], succeeds: false),
        Call(tool: "vm_rename", arguments: ["vm": "alpine", "name": "Other"], succeeds: false),
        Call(tool: "vm_start", arguments: ["name": "alpine", "wait_seconds": 99], succeeds: false),
        Call(tool: "vm_create", arguments: ["name": "Not/A Name"], succeeds: false),
        Call(tool: "vm_import", arguments: ["path": "relative/disk.vmdk"], succeeds: false),
        Call(tool: "vm_delete", arguments: ["vm": "alpine", "wait_seconds": 99], succeeds: false),
        Call(tool: "vm_grow_disk", arguments: ["vm": "alpine", "size_gib": 64, "wait_seconds": 99], succeeds: false),
        Call(tool: "vm_suspend", arguments: ["vm": "alpine", "wait_seconds": 99], succeeds: false),
        Call(
            tool: "vm_revert", arguments: ["vm": "alpine", "snapshot": "before", "wait_seconds": 99], succeeds: false),
        Call(tool: "vm_exec", arguments: ["vm": "alpine", "argv": [], "wait_seconds": 99], succeeds: false),
        Call(tool: "vm_read_file", arguments: ["vm": "alpine", "path": "relative"], succeeds: false),
        Call(tool: "vm_write_file", arguments: ["vm": "alpine", "path": "relative", "content": "x"], succeeds: false),
        Call(
            tool: "vm_push", arguments: ["vm": "alpine", "host_path": "relative", "guest_path": "/tmp/x"],
            succeeds: false),
        Call(
            tool: "vm_pull", arguments: ["vm": "alpine", "guest_path": "/etc/hostname", "host_path": "relative"],
            succeeds: false),
        Call(
            tool: "vm_run", arguments: ["source": "alpine", "argv": ["true"], "wait_seconds": 99], succeeds: false),
        Call(tool: "vm_workspace_push", arguments: ["vm": "alpine", "host_path": "relative"], succeeds: false),
        Call(tool: "vm_workspace_diff", arguments: ["vm": "alpine", "output_path": "relative"], succeeds: false),
        Call(tool: "job_status", arguments: ["job": "not-a-job"], succeeds: false),
        Call(tool: "job_output", arguments: ["job": "not-a-job"], succeeds: false),
        Call(tool: "job_cancel", arguments: ["job": "not-a-job"], succeeds: false),
        // Only an agent's session holds a lease.
        Call(tool: "control_acquire", arguments: ["vm": "alpine"], succeeds: false),
        Call(tool: "control_release", arguments: ["vm": "alpine"], succeeds: false),
        Call(tool: "vm_egress", arguments: ["vm": "alpine", "mode": "blocked"], succeeds: true),
        Call(tool: "vm_usb_devices", arguments: ["vm": "alpine"], succeeds: true),
        // Nothing is given to OSMates, and the machine remembers nothing.
        Call(tool: "vm_usb_attach", arguments: ["vm": "alpine", "device": "0781:5581"], succeeds: false),
        Call(tool: "vm_usb_detach", arguments: ["vm": "alpine", "device": "0781:5581"], succeeds: false),
        Call(tool: "vm_stop", arguments: ["vm": "alpine", "force": true], succeeds: true),
    ]

    @Test func callGivesEveryToolsStructuredContent() async throws {
        let command = try await Machine()
        let mcp = try await Machine()
        #expect(Self.calls.map(\.tool).sorted() == VirtualMachineToolbox.allTools.map(\.name).sorted())

        for call in Self.calls {
            let output = await command.run.run(call.tool, arguments: call.arguments, json: true)
            let served = try await mcp.harness.callTool(call.tool, .object(call.arguments))
            let hasImage = served["content"]?.arrayValue?.contains { $0["type"] == "image" } ?? false
            var expected = served["structuredContent"]
            if hasImage {
                guard
                    case .result(let result) = await mcp.toolbox.call(
                        call.tool, arguments: call.arguments, context: MCPCallContext())
                else { throw CancellationError() }
                expected = result.structuredContent
            }
            #expect((served["isError"] != true) == call.succeeds, "call \(call.tool): \(served)")
            Self.compare(output, with: expected, isError: served["isError"] == true, "call \(call.tool)")
        }
    }

    // A success prints the structured content on standard output; a failure prints MCP's error object last on standard
    // error, and a failed check prints its fields too.
    static func compare(
        _ output: AgentToolRun.Output, with expected: JSONValue?, isError: Bool, _ command: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        func decoded(_ line: String?) -> JSONValue? {
            line.flatMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }.map(stable)
        }
        guard isError else {
            #expect(output.outcome == .succeeded, "\(command)", sourceLocation: sourceLocation)
            #expect(
                decoded(output.standardOutput) == expected.map(stable), "\(command)", sourceLocation: sourceLocation)
            return
        }
        var fields = expected?.objectValue ?? [:]
        let error = fields.removeValue(forKey: "error")
        let last = decoded(output.standardError.last)
        if fields.keys.contains(where: { !["job", "state"].contains($0) }) {
            #expect(
                decoded(output.standardOutput) == stable(.object(fields)), "\(command)", sourceLocation: sourceLocation)
            #expect(last == error.map { stable(["error": $0]) }, "\(command)", sourceLocation: sourceLocation)
        } else {
            #expect(output.standardOutput == nil, "\(command)", sourceLocation: sourceLocation)
            #expect(last == expected.map(stable), "\(command)", sourceLocation: sourceLocation)
        }
    }

    // What differs between two runs of one call: when it ran, how long it took and an element read's random id.
    static let differingKeys: Set<String> = [
        "elapsed", "time", "date", "updatedAt", "createdAt", "startedAt", "checkedAt", "readId",
    ]

    static func stable(_ value: JSONValue) -> JSONValue {
        switch value {
        case .object(let members):
            .object(members.filter { !differingKeys.contains($0.key) }.mapValues(stable))
        case .array(let items): .array(items.map(stable))
        default: value
        }
    }

    @Test func aFailureEndsWithMCPsError() async throws {
        let machine = try await Machine()
        let outdated = await machine.run.run(
            "input_actions",
            arguments: [
                "vm": "alpine", "actions": [["action": "click", "coordinate": [1, 1]]], "frame_id": "00000001-1",
            ],
            json: true)
        machine.control.displayOutcomes = [.failed(reason: "the guest refused it")]
        let check = await machine.run.run(
            "vm_resize", arguments: ["vm": "alpine", "width": 1280, "height": 800], json: true)
        let text = await machine.run.run("screen_capture", arguments: ["vm": "missing"], json: false)

        #expect(outdated.outcome == .failed(.wrongInput) && outdated.standardOutput == nil)
        #expect(check.outcome == .checkFailed)
        #expect(check.standardOutput.map { $0.contains(#""verification":{"#) && !$0.contains(#""error""#) } == true)
        #expect(text.outcome == .failed(.wrongInput) && text.standardOutput == nil)
        #expect(text.standardError.last?.contains("No running virtual machine is named \"missing\"") == true)
        let schema = try SchemaValidator(try ToolOutputs.errorSchema())
        for output in [outdated, check] {
            let last = try #require(output.standardError.last)
            #expect(try schema.violations(of: Data(last.utf8), mode: .strict).isEmpty, "\(last)")
        }

        let gated = try await GatedHarness(profile: .readOnly)
        let refused = await gated.run.run("vm_start", arguments: ["name": "dev"], json: true)
        let pending = await gated.run.run("vm_info", arguments: ["vm": "dev", "wait_seconds": 0], json: true)
        #expect(refused.outcome == .failed(.failed), "notPermitted exits 1")
        #expect(refused.standardError.last?.contains(#""message":"This session's profile, read-only,"#) == true)
        #expect(pending.outcome == .failed(.temporary), "approvalPending exits 75")
        #expect(pending.standardError.last?.contains(#""code":"approvalPending""#) == true)
    }
}

// A running machine, the toolbox `osmates agent` builds over it, and the images it would save.
struct Machine {
    let control: FakeMachineControl
    let harness: Harness
    let toolbox: VirtualMachineToolbox
    let run: AgentToolRun
    let images = Locked<[String]>([])

    init(clock: any Clock<Duration> = ContinuousClock()) async throws {
        control = FakeMachineControl(screenshot: try VirtualMachineToolboxTests.png(width: 1024, height: 768))
        let harness = Harness(control: control)
        self.harness = harness
        var toolbox = VirtualMachineToolbox(
            service: harness.supervisor, jobs: harness.jobs, recognizer: FakeTextRecognizer(),
            openFile: { _ in throw CancellationError() }, openSource: { _ in throw CancellationError() })
        toolbox.clock = clock
        self.toolbox = toolbox
        let images = images
        run = AgentToolRun(
            toolbox: toolbox, call: "700@700",
            saveImage: { data, suffix in
                let count = images.withLock { saved in
                    saved.append(suffix)
                    return saved.count
                }
                return "/Users/me/Library/Caches/com.osmates.OSMates/agent/700-\(count).\(suffix)"
            })
        var spec = VirtualMachineSpec(
            name: "alpine", cpuCount: 1, memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/Image"), commandLine: "")),
            display: DisplaySpec(width: 1024, height: 768))
        spec.id = Self.id
        _ = try await harness.supervisor.start(spec)
        _ = try await harness.supervisor.checkIn(spec.id, worker: 7, control: control)
        try await harness.supervisor.report(.running, detail: nil, for: spec.id)
    }

    // One identifier for every fake, so that two in one state answer alike.
    static let id = VirtualMachineID(
        UUID(uuid: (0x71, 0x8E, 0xC6, 0x4F, 0x8B, 0xC8, 0x4D, 0xA7, 0xA4, 0xBD, 0x5B, 0xA0, 0x67, 0x06, 0xFC, 0xB2)))
}

extension GatedHarness {
    // `osmates agent` in this session: the gate holds it to the session's profile, whatever the toolbox lists.
    var run: AgentToolRun {
        AgentToolRun(
            toolbox: VirtualMachineToolbox(
                service: gate, jobs: gate, access: gate, recognizer: FakeTextRecognizer(), profile: .full,
                openFile: { _ in throw CancellationError() }, openSource: { _ in throw CancellationError() }),
            call: "700@700", saveImage: { _, _ in throw CancellationError() })
    }
}

@Suite(.timeLimit(.minutes(1))) struct AgentToolRunTests {
    // A signal cancels the run mid-hold: the key still goes up, and the command says it was interrupted.
    @Test func aCancelledHoldLetsGo() async throws {
        let clock = ManualClock()
        let machine = try await Machine(clock: clock)
        let control = machine.control
        let run = machine.run
        let task = Task {
            await run.run(
                "input_actions",
                arguments: ["vm": "alpine", "actions": [["action": "hold_key", "text": "shift", "duration": 60]]],
                json: true)
        }
        try await eventually(timeout: .seconds(30), every: .milliseconds(5)) { clock.sleepers != 0 }
        #expect(clock.sleepers == 1 && control.performed == [.keyDown(.shift)], "the key is down and held")

        task.cancel()
        let output = await task.value

        #expect(control.performed == [.keyDown(.shift), .keyUp(.shift)])
        #expect(output.outcome == .interrupted)
    }

    @Test func eachImageIsSavedAndNamedOnStandardError() async throws {
        let machine = try await Machine()

        let output = await machine.run.run("screen_capture", arguments: ["vm": "alpine", "format": "png"], json: false)

        #expect(machine.images.value == ["png"])
        #expect(output.standardError == ["image: /Users/me/Library/Caches/com.osmates.OSMates/agent/700-1.png"])
        #expect(output.standardOutput?.hasPrefix("Screenshot of alpine, frame_id 5e0c9b21-1") == true)
    }

    @Test func anImageNotSavedFailsTheCommand() async throws {
        let machine = try await Machine()
        let run = AgentToolRun(
            toolbox: machine.toolbox, call: "700@700",
            saveImage: { _, _ in throw AgentImageFolder.Problem.link("/x") })

        let output = await run.run("screen_capture", arguments: ["vm": "alpine"], json: true)

        #expect(output.outcome == .failed(.failed))
        #expect(output.standardOutput?.contains(#""frameId":"5e0c9b21-1""#) == true)
        #expect(output.standardError.first?.contains("could not be saved") == true)
        let last = try #require(output.standardError.last)
        #expect(last.contains(#""message":"The image could not be saved: "#))
        let schema = try SchemaValidator(try ToolOutputs.errorSchema())
        #expect(try schema.violations(of: Data(last.utf8), mode: .strict).isEmpty, "\(last)")

        let plain = await run.run("screen_capture", arguments: ["vm": "alpine"], json: false)
        #expect(plain.outcome == .failed(.failed))
        #expect(
            plain.standardError == [
                "osmates: The image could not be saved: /x is a link; OSMates writes images "
                    + "only into a folder of its own."
            ])
    }

    // Cancelled before its first step: nothing goes to the guest, and the command says it was interrupted.
    @Test func aCancelledCallPerformsNoStep() async throws {
        let machine = try await Machine()
        let run = machine.run
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await run.run(
                "input_actions",
                arguments: [
                    "vm": "alpine", "actions": [["action": "key", "text": "a"], ["action": "key", "text": "b"]],
                ],
                json: true)
        }

        let output = await task.value

        #expect(machine.control.performed.isEmpty)
        #expect(output.outcome == .interrupted)
    }

    // A signal that came after the tool did what it was asked leaves its result as it is.
    @Test func aCallThatWorkedBeforeTheSignalSucceeds() async throws {
        let machine = try await Machine()
        let run = machine.run
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await run.run("vm_list", arguments: [:], json: true)
        }

        let output = await task.value

        #expect(output.outcome == .succeeded)
        #expect(output.standardOutput?.contains(#""name":"alpine""#) == true)
    }
}
