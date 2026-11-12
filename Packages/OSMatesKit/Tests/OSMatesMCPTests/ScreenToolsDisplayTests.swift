import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// screen_capture, screen_wait and screen_text take a display, counted from 0, which a Windows machine on OSMates'
// engine has up to 4 of (ADR-0188).
extension ScreenToolsTests {
    func startWindows(displays: Int) async throws {
        var spec = VirtualMachineSpec(
            name: "win", cpuCount: 2, memorySize: 4 << 30,
            boot: .firmware(
                FirmwareBoot(
                    code: URL(filePath: "/win/firmware.fd"), variables: URL(filePath: "/win/nvram.bin"),
                    processor: .standard)),
            disks: [DiskSpec(image: URL(filePath: "/win/disk.img"))], display: DisplaySpec(width: 1024, height: 768),
            displayCount: displays, guestSystem: .windows)
        spec.id = VirtualMachineID()
        _ = try await harness.supervisor.start(spec)
        _ = try await harness.supervisor.checkIn(spec.id, worker: 7, control: control)
        try await harness.supervisor.report(.running, detail: nil, for: spec.id)
    }

    @Test func theScreenToolsReadTheDisplayTheyName() async throws {
        try await startWindows(displays: 2)

        let shot = try await call("screen_capture", ["vm": "win", "display": 1, "max_long_edge": 512])
        _ = try await call("screen_wait", ["vm": "win", "display": 1, "until": "stable", "screenshot": false])
        let lines = try await call("screen_text", ["vm": "win", "display": 1])
        let first = try await call("screen_capture", ["vm": "win"])

        #expect(text(shot).contains("Screenshot of display 1 of win") && shot.structuredContent?["display"] == 1)
        #expect(text(lines).contains("Text on win's display 1") && lines.structuredContent?["display"] == 1)
        #expect(text(first).contains("Screenshot of win,") && first.structuredContent?["display"] == nil)
        #expect(Set(control.askedDisplays) == [0, 1] && control.askedDisplays.last == 0)
    }

    @Test func refusesADisplayTheMachineLacks() async throws {
        try await startMachine()

        let refused = await toolbox.call(
            "screen_capture", arguments: ["vm": "alpine", "display": 1], context: MCPCallContext())
        let outOfRange = await toolbox.call(
            "screen_wait", arguments: ["vm": "alpine", "display": 4], context: MCPCallContext())

        guard case .result(let result) = refused, case .result(let range) = outOfRange else {
            Issue.record("not tool results: \(refused), \(outOfRange)")
            return
        }
        #expect(result.isError == true && text(result).contains("one display, display 0"))
        #expect(range.isError == true && text(range).contains("display must be a whole number from 0 to 3"))
        #expect(!control.askedDisplays.contains(1))
    }
}
