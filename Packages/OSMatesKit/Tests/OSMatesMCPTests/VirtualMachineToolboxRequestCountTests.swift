import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// What an input call asks of osmatesd, request by request, and of the worker's display (ADR-0074 point 14).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineToolboxRequestCountTests {
    struct NoResult: Error {}

    let control: FakeMachineControl
    let supervisor: VirtualMachineSupervisor
    let service: TracedService
    let toolbox: VirtualMachineToolbox

    init() throws {
        control = FakeMachineControl(screenshot: try VirtualMachineToolboxTests.png(width: 1024, height: 768))
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: .fake(),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(running: [99]), processIdentifier: 1,
            version: "1")
        service = TracedService(supervisor)
        toolbox = VirtualMachineToolbox(
            service: service,
            jobs: JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem()),
            recognizer: FakeTextRecognizer(), session: 99,
            openFile: { path in
                HandedFile(handle: try FileHandle(forReadingFrom: URL(filePath: path)), name: path)
            })
    }

    func startMachine() async throws {
        var spec = VirtualMachineSpec(
            name: "alpine", cpuCount: 1, memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/Image"), commandLine: "")),
            display: DisplaySpec(width: 1024, height: 768))
        spec.id = VirtualMachineID()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)
    }

    func call(_ tool: String, _ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        guard case .result(let result) = await toolbox.call(tool, arguments: arguments, context: MCPCallContext())
        else {
            throw NoResult()
        }
        return result
    }

    func act(_ actions: JSONValue, _ extra: [String: JSONValue] = [:]) async throws -> MCPToolResult {
        try await call("input_actions", extra.merging(["vm": "alpine", "actions": actions]) { $1 })
    }

    func text(_ result: MCPToolResult) -> String {
        result.content.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined(separator: "\n")
    }

    // The fake's wait for the display reads its state too, so the reads besides the verify's wait are the call's own.
    @Test func oneKeyIsFourRequests() async throws {
        try await startMachine()

        let result = try await act([["action": "key", "text": "shift"]])

        #expect(!result.isError, "\(text(result))")
        #expect(service.calls == ["virtualMachines", "displayState", "perform", "waitForDisplay"])
        #expect(control.displayStateReads - control.displayWaits.count == 1)
        #expect(control.performed == [.press(Keystroke(.shift))])
    }

    @Test func eachInputStepIsOneRequest() async throws {
        try await startMachine()

        let result = try await act([
            ["action": "key_down", "key": "ctrl"], ["action": "left_click", "coordinate": [10, 10]],
            ["action": "key_up", "key": "ctrl"],
        ])

        #expect(!result.isError, "\(text(result))")
        #expect(
            service.calls == [
                "virtualMachines", "displayState", "perform", "perform", "perform", "waitForDisplay",
            ])
    }

    @Test func aScreenshotAfterIsOneMore() async throws {
        try await startMachine()

        let result = try await act([["action": "key", "text": "shift"]], ["screenshot_after": true])

        #expect(!result.isError, "\(text(result))")
        #expect(service.calls == ["virtualMachines", "displayState", "perform", "waitForDisplay", "screenshot"])
    }

    @Test func anActionThatDoesNotParseIsTwoRequests() async throws {
        try await startMachine()

        let result = try await act([["action": "teleport"]])

        #expect(result.isError)
        #expect(text(result).hasSuffix("Nothing was performed."), "\(text(result))")
        #expect(service.calls == ["virtualMachines", "displayState"])
    }

    @Test func typeTextIsFourRequests() async throws {
        try await startMachine()

        let result = try await call("type_text", ["vm": "alpine", "text": "hello", "method": "keys"])

        #expect(!result.isError, "\(text(result))")
        #expect(service.calls == ["virtualMachines", "displayState", "perform", "waitForDisplay"])
    }
}
