import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// Every tool's result carries what its text says as structured content, which `osmates agent --json` prints; the server
// leaves it out of a result with an image, for Codex (ADR-0036 point 3, ADR-0143).
@Suite(.timeLimit(.minutes(1))) struct ScreenToolsTests {
    let control: FakeMachineControl
    let harness: Harness
    let toolbox: VirtualMachineToolbox

    init() throws {
        control = FakeMachineControl(screenshot: try VirtualMachineToolboxTests.png(width: 1024, height: 768))
        let harness = Harness(control: control)
        self.harness = harness
        toolbox = VirtualMachineToolbox(
            service: harness.supervisor, jobs: harness.jobs, recognizer: FakeTextRecognizer(),
            openFile: { _ in throw CancellationError() }, openSource: { _ in throw CancellationError() })
    }

    func startMachine() async throws {
        var spec = VirtualMachineSpec(
            name: "alpine", cpuCount: 1, memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/Image"), commandLine: "")),
            display: DisplaySpec(width: 1024, height: 768))
        spec.id = VirtualMachineID()
        _ = try await harness.supervisor.start(spec)
        _ = try await harness.supervisor.checkIn(spec.id, worker: 7, control: control)
        try await harness.supervisor.report(.running, detail: nil, for: spec.id)
    }

    func call(_ tool: String, _ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        guard case .result(let result) = await toolbox.call(tool, arguments: arguments, context: MCPCallContext())
        else { throw CancellationError() }
        ToolResultCheck.check(result, tool: tool)
        return result
    }

    func text(_ result: MCPToolResult) -> String {
        result.content.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined(separator: "\n")
    }

    @Test func theStructuredContentSaysWhatTheTextSays() async throws {
        try await startMachine()
        control.pointer = DisplayPoint(x: 40, y: 50)

        let shot = try await call("screen_capture", ["vm": "alpine", "max_long_edge": 512])
        let zoom = try await call("screen_capture", ["vm": "alpine", "region": [100, 100, 356, 228], "format": "png"])
        let actions = try await call(
            "input_actions",
            [
                "vm": "alpine",
                "actions": [
                    ["action": "mouse_move", "coordinate": [40, 50]], ["action": "cursor_position"],
                    ["action": "zoom", "region": [0, 0, 512, 384]],
                ],
            ])

        let fields = try #require(shot.structuredContent)
        #expect(text(shot).contains("frame_id 5e0c9b21-1") && fields["frame_id"] == "5e0c9b21-1")
        #expect(text(shot).contains("512 x 384 pixels") && fields["width"] == 512 && fields["height"] == 384)
        #expect(text(shot).contains("display 1024 x 768") && fields["display_width"] == 1024)
        #expect(fields["display_height"] == 768 && fields["scale"] == 2 && fields["format"] == "jpeg")
        #expect(fields["region"] == nil)
        let zoomed = try #require(zoom.structuredContent)
        #expect(text(zoom).contains("(100, 100) to (356, 228)") && zoomed["region"] == [100, 100, 356, 228])
        #expect(zoomed["width"] == 256 && zoomed["scale"] == 1 && zoomed["format"] == "png")

        let performed = try #require(actions.structuredContent)
        #expect(text(actions).contains("Performed 3 action(s)") && performed["performed"] == 3)
        let verification = try #require(performed["verification"])
        #expect(text(actions).contains(verification["evidence"]?.stringValue ?? "none"))
        #expect(text(actions).contains("X=40, Y=50") && performed["cursor"] == ["x": 40, "y": 50])
        #expect(performed["screenshots"]?.arrayValue?.first?["region"] == [0, 0, 512, 384])
    }

    @Test func aWaitWithAScreenshotCarriesIt() async throws {
        try await startMachine()

        let result = try await call(
            "screen_wait", ["vm": "alpine", "until": "stable", "timeout_seconds": 1, "max_long_edge": 256])

        let fields = try #require(result.structuredContent)
        #expect(fields["satisfied"] == true && fields["frame_id"] == "5e0c9b21-1")
        #expect(fields["screenshot"]?["width"] == 256 && fields["screenshot"]?["frame_id"] == "5e0c9b21-1")
    }

    @Test func aStopSaysWhatItDid() async throws {
        try await startMachine()

        let stopped = try await call("vm_stop", ["vm": "alpine", "force": true])

        #expect(text(stopped).contains("Powered alpine off.") && stopped.structuredContent == ["outcome": "poweredOff"])
    }

    @Test func aShutdownSaysWhatItDid() async throws {
        try await startMachine()

        let asked = try await call("vm_stop", ["vm": "alpine"])

        #expect(
            text(asked).hasPrefix("Asked alpine to shut down.") && asked.structuredContent?["outcome"] == "shutdown")
    }

    // A failure after a step that made an image keeps its error over MCP, image or not (ADR-0130).
    @Test func aFailureWithAnImageKeepsItsError() async throws {
        try await startMachine()

        let failed = try await harness.callTool(
            "input_actions",
            ["vm": "alpine", "actions": [["action": "zoom", "region": [0, 0, 512, 384]], ["action": "left_click"]]])

        #expect(failed["content"]?.arrayValue?.contains { $0["type"] == "image" } == true)
        #expect(failed["isError"] == true)
        let error = try #require(failed["structuredContent"]?["error"])
        #expect(error["kind"] == "wrongInput" && error["message"]?.stringValue?.contains("pointer") == true)
    }

    @Test func anImageResultCarriesNoStructuredContent() async throws {
        try await startMachine()
        control.guest.copyInGuest(
            ClipboardContent(
                image: try ClipboardImage(png: try VirtualMachineToolboxTests.png(width: 64, height: 32).png)))

        let shot = try await harness.callTool("screen_capture", ["vm": "alpine"])
        let clipboard = try await harness.callTool("vm_read_clipboard", ["vm": "alpine"])
        let moved = try await harness.callTool(
            "input_actions", ["vm": "alpine", "actions": [["action": "mouse_move", "coordinate": [1, 2]]]])
        let waited = try await harness.callTool(
            "screen_wait", ["vm": "alpine", "until": "stable", "screenshot": false, "timeout_seconds": 1])

        for result in [shot, clipboard] {
            #expect(result["content"]?.arrayValue?.contains { $0["type"] == "image" } == true)
            #expect(result["structuredContent"] == nil)
        }
        #expect(moved["structuredContent"]?["performed"] == 1)
        #expect(waited["structuredContent"]?["satisfied"] == true)
        let read = try await call("vm_read_clipboard", ["vm": "alpine"])
        #expect(
            read.structuredContent?["image"]?["width"] == 64 && read.structuredContent?["image"]?["shown_width"] == 64)
    }
}
