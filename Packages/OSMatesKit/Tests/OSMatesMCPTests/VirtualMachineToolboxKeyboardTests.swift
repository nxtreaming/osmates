import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// Agents' keys never pass the window's keyboard shortcuts, and a hold lets its keys go (ADR-0054).
extension VirtualMachineToolboxTests {
    @Test func keysAreSentAsNamed() async throws {
        try await startMachine()

        _ = try await act([
            ["action": "key", "text": "cmd+c"], ["action": "keypress", "keys": ["IntlYen"]],
            ["action": "key_down", "key": "Lang2"],
        ])

        #expect(
            control.performed == [
                .press(Keystroke(.c, modifiers: [.command])), .press(Keystroke(.intlYen)), .keyDown(.lang2),
            ])
    }

    // A client that cancels the call mid-hold, as one that goes away does; the guest must not keep the key.
    @Test func aCancelledHoldStillLetsItsKeysGo() async throws {
        let clock = ManualClock()
        let control = control
        let harness = Harness(control: control, holdClock: clock)
        try await startMachine(on: harness)
        let call: JSONValue = [
            "jsonrpc": "2.0", "id": 4242, "method": "tools/call",
            "params": [
                "name": "input_actions", "_meta": Harness.modernMeta,
                "arguments": ["vm": "alpine", "actions": [["action": "hold_key", "text": "cmd", "duration": 60]]],
            ],
        ]
        await harness.server.receive(try JSONEncoder().encode(call))
        try await Self.until { clock.sleepers == 1 }
        #expect(control.performed == [.keyDown(.command)], "the key is down and held")

        try await harness.notify("notifications/cancelled", ["requestId": 4242])

        try await Self.until { control.performed.count == 2 }
        #expect(control.performed == [.keyDown(.command), .keyUp(.command)])
    }

    // The cancel lands while the worker has the key-down: the call ends at once, and the keys still go up.
    @Test func aHoldCancelledDuringItsKeyDownStillLetsItsKeysGo() async throws {
        let clock = ManualClock()
        let control = control
        let harness = Harness(control: control, holdClock: clock)
        try await startMachine(on: harness)
        control.hang("perform")
        let call: JSONValue = [
            "jsonrpc": "2.0", "id": 4243, "method": "tools/call",
            "params": [
                "name": "input_actions", "_meta": Harness.modernMeta,
                "arguments": ["vm": "alpine", "actions": [["action": "hold_key", "text": "ctrl+a", "duration": 60]]],
            ],
        ]
        await harness.server.receive(try JSONEncoder().encode(call))
        try await Self.until { control.held("perform") == 1 }

        try await harness.notify("notifications/cancelled", ["requestId": 4243])
        control.answer("perform")

        try await Self.until { control.performed.count == 4 }
        // The fake may record a release that waited beside the key-down first; the worker takes them as they came.
        #expect(
            Set(control.performed) == [.keyDown(.control), .keyDown(.a), .keyUp(.a), .keyUp(.control)],
            "\(control.performed)")
    }

    // A key-down whose answer is lost may have pressed the keys; the release goes, and the call names the key-down's
    // failure, not the release's.
    @Test func aHoldWhoseKeyDownFailsStillSendsItsRelease() async throws {
        try await startMachine()
        control.refuseInput(inTurn: [.controlFailed("key-down lost"), .controlFailed("release lost")])

        let result = try await act([["action": "hold_key", "text": "cmd", "duration": 60]])

        #expect(control.performers.count == 2, "the key-down and its release")
        #expect(result["isError"] == true)
        #expect(
            text(result).hasPrefix("Action 1 of 1 failed: The worker could not carry out the request: "),
            "\(text(result))")
        #expect(text(result).contains("key-down lost"), "\(text(result))")
        #expect(!text(result).contains("release lost"), "\(text(result))")
    }

    static func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(condition())
    }

    @Test func describeNamesTheShortcutsForWindowsAndLinuxOnly() {
        func described(_ system: GuestOperatingSystem, _ shortcuts: ShortcutProfile?) -> String {
            var machine = MachineConfiguration(
                name: "vm", operatingSystem: system, cpuCount: 2, memorySize: 4 << 30, diskSize: 64 << 30,
                network: nil, account: GuestAccount(user: "dat"))
            machine.shortcuts = shortcuts
            let status = VirtualMachineStatus(id: machine.id, name: machine.name, state: .stopped)
            return VirtualMachineToolbox.describe(MachineInfo(status: status, configuration: machine)).description
        }

        #expect(described(.windows, nil).contains("Shortcuts: Mac Style, for the person's keys in the window."))
        #expect(described(.linux, .pc).contains("Shortcuts: PC Style, for the person's keys in the window."))
        #expect(!described(.macOS, nil).contains("Shortcuts:"))
    }

    @Test func inputActionsNameTheISOAndJISKeys() throws {
        let tool = try #require(VirtualMachineToolbox.allTools.first { $0.name == "input_actions" })
        #expect(tool.description.contains("IntlBackslash, IntlYen, IntlRo, Lang1, Lang2"))
        #expect(tool.description.contains("Keys go as named, whatever the window's shortcuts"))
        // On Windows, letters with a modifier follow the guest's layout (ADR-0115).
        #expect(tool.description.contains("follows the guest's layout"))
    }
}
