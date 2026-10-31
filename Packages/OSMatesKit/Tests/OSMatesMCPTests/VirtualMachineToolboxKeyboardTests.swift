import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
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
        try await startMachine()
        let control = control
        let call: JSONValue = [
            "jsonrpc": "2.0", "id": 4242, "method": "tools/call",
            "params": [
                "name": "input_actions", "_meta": Harness.modernMeta,
                "arguments": ["vm": "alpine", "actions": [["action": "hold_key", "text": "cmd", "duration": 60]]],
            ],
        ]
        await harness.server.receive(try JSONEncoder().encode(call))
        for _ in 0..<1000 where control.performed.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(control.performed == [.keyDown(.command)])

        try await harness.notify("notifications/cancelled", ["requestId": 4242])

        for _ in 0..<1000 where control.performed.count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(control.performed == [.keyDown(.command), .keyUp(.command)])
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
