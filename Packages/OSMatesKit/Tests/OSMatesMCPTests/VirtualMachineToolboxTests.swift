import CoreGraphics
import Foundation
import ImageIO
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

@Suite(.timeLimit(.minutes(1))) struct VirtualMachineToolboxTests {
    let control: FakeMachineControl
    // A call's wait for its job and a held key count on it, so a slow runner can't run a wait out.
    let clock = ManualClock()
    let harness: Harness

    init() throws {
        let guest = FakeGuestAgent { command in
            GuestCommandResult(
                exitCode: command.arguments.first == "false" ? 2 : 0,
                standardOutput: Data(command.arguments.joined(separator: " ").utf8),
                standardError: Data((command.user ?? "root").utf8))
        }
        control = FakeMachineControl(screenshot: try Self.png(width: 1024, height: 768), guest: guest)
        harness = Harness(
            control: control,
            recognizer: FakeTextRecognizer([
                ScreenText(text: "Save", confidence: 0.9, x: 100, y: 200, width: 80, height: 20)
            ]), clock: clock)
    }

    func startMachine(on harness: Harness? = nil) async throws {
        let harness = harness ?? self.harness
        var spec = VirtualMachineSpec(
            name: "alpine", cpuCount: 1, memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/Image"), commandLine: "")),
            display: DisplaySpec(width: 1024, height: 768))
        spec.id = VirtualMachineID()
        _ = try await harness.supervisor.start(spec)
        _ = try await harness.supervisor.checkIn(spec.id, worker: 7, control: control)
        try await harness.supervisor.report(.running, detail: nil, for: spec.id)
    }

    func text(_ result: JSONValue) -> String {
        (result["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
    }

    func act(_ actions: JSONValue, _ extra: [String: JSONValue] = [:]) async throws -> JSONValue {
        var arguments = extra
        arguments["vm"] = "alpine"
        arguments["actions"] = actions
        return try await harness.callTool("input_actions", .object(arguments))
    }

    // Diagnostics are the person's: no tool gathers them, and vm_logs keeps its sources (ADR-0100 point 16).
    @Test func listsNoDiagnosticsTool() throws {
        let tools = VirtualMachineToolbox.allTools
        #expect(tools.count == 46)
        for tool in tools {
            for text in [tool.name, tool.title, tool.description] {
                #expect(!text.lowercased().contains("diagnos"), "\(tool.name)")
            }
        }
        let logs = try #require(tools.first { $0.name == "vm_logs" })
        let sources = logs.inputSchema["properties"]?["source"]?["enum"]?.arrayValue?.compactMap(\.stringValue)
        #expect(sources == ["console", "worker", "events", "egress"])
    }

    @Test func stopsAMachineOrPowersItOff() async throws {
        try await startMachine()

        let asked = try await harness.callTool("vm_stop", ["vm": "alpine"])
        #expect(text(asked) == "Asked alpine to shut down.")
        let id = try #require(try await harness.supervisor.virtualMachines().first?.id)
        let wait = ShutdownWait(work: .installingUpdates, percent: 19, since: .now)
        try await harness.supervisor.report(
            .stopping, detail: "Windows is installing updates (19%, 4 min so far).", shutdownWait: wait, for: id)

        let waiting = try await harness.callTool("vm_stop", ["vm": "alpine"])
        #expect(text(waiting) == "Asked alpine to shut down. Windows is installing updates (19%, 4 min so far).")
        let info = try await harness.callTool("vm_info", ["vm": "alpine"])
        #expect(info["structuredContent"]?["status"]?["shutdownWait"]?["percent"] == 19)
        let forced = try await harness.callTool("vm_stop", ["vm": "alpine", "force": true])
        #expect(text(forced) == "Powered alpine off.")
        #expect(control.powerOffCount == 1)
    }

    @Test func listsMachinesWithTheirDisplays() async throws {
        try await startMachine()

        let result = try await harness.callTool("vm_list", [:])

        #expect(result["structuredContent"]?["machines"]?.arrayValue?.first?["display"]?["width"] == 1024)
    }

    @Test func listsWhyAMachineIsPaused() async throws {
        try await startMachine()
        let id = try #require(try await harness.supervisor.virtualMachines().first?.id)
        try await harness.supervisor.report(.paused, detail: "the volume holding /disk.img is full", for: id)

        let result = try await harness.callTool("vm_list", [:])

        #expect(text(result).contains("paused (the volume holding /disk.img is full)"), "\(text(result))")
    }

    // ADR-0048: the person's pause is one more reason, which agents read before they touch the machine.
    @Test func infoSaysWhyAMachineIsPaused() async throws {
        try await startMachine()
        let id = try #require(try await harness.supervisor.virtualMachines().first?.id)
        try await harness.supervisor.report(
            .paused, detail: PauseReason.person.description, pauseReason: .person, for: id)

        let result = try await harness.callTool("vm_info", ["vm": "alpine"])

        #expect(text(result).contains("is paused: the person paused it."), "\(text(result))")
        #expect(result["structuredContent"]?["status"]?["pauseReason"] != nil, "\(result)")
    }

    // ADR-0073: a machine paused before the volume filled says when it continues, and that a stop shuts it down.
    @Test func listsWhyAMachineIsPausedForRoom() async throws {
        try await startMachine()
        let id = try #require(try await harness.supervisor.virtualMachines().first?.id)
        let low = PauseReason.volumeLow(path: "/disk.img", resumesAt: 6 << 30)
        try await harness.supervisor.report(.paused, detail: low.description, pauseReason: low, for: id)

        let result = try await harness.callTool("vm_info", ["vm": "alpine"])

        #expect(text(result).contains("is paused: \(low.description)."), "\(text(result))")
        #expect(low.description.hasSuffix("free, not counting purgeable space"))
        #expect(result["structuredContent"]?["status"]?["pauseReason"]?["volumeLow"] != nil, "\(result)")
    }

    @Test func saysWhyAStartWasRefused() async throws {
        let store = FakeMachineStore()
        let harness = Harness(store: store, clock: clock)
        try await store.update(
            MachineConfiguration(
                name: "dev", operatingSystem: .linux, cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
                account: GuestAccount(user: "me")))
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 40 << 30, free: 4 << 30))

        let result = try await harness.callTool("vm_start", ["name": "dev"])

        #expect(result["isError"] == true)
        let refusal = ServiceError.insufficientSpace(
            needed: 6 << 30, available: 4 << 30, volume: "Macintosh HD", purpose: .start)
        #expect(text(result).contains(refusal.description), "\(text(result))")
        #expect(refusal.description.contains("not counting purgeable space, and starting the machine needs"))
    }

    // A failure's detail is a sentence of its own (ADR-0051), and the line about the machine ends once.
    @Test func endsAFailuresSentenceOnce() {
        let damaged = "The TPM's state in /m/tpm/tpm2-00.permall is damaged: it does not begin with OSMates' header."
        let failed = VirtualMachineStatus(id: VirtualMachineID(), name: "win", state: .failed, detail: damaged)
        let paused = VirtualMachineStatus(
            id: VirtualMachineID(), name: "win", state: .paused, detail: PauseReason.person.description)

        #expect(VirtualMachineToolbox.state(of: failed) + "." == "failed: \(damaged)")
        #expect(VirtualMachineToolbox.state(of: paused) == "paused: the person paused it")
    }

    @Test func describesAPausedInstallation() {
        let request = MachineRequest(
            name: "win", image: "windows-11", cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30)
        let status = CreationStatus(
            creation: MachineCreation(request: request), state: .inProgress(step: .installingWindows, job: nil),
            pauseReason: "the volume holding /disk.img is full")

        let line = VirtualMachineToolbox.describe(status).description

        #expect(line.contains("creating, installing windows, paused: the volume holding /disk.img is full"), "\(line)")
    }

    // MARK: - Input vocabulary

    @Test func takesAnthropicsActions() async throws {
        try await startMachine()

        let result = try await act([
            ["action": "left_click", "coordinate": [100, 200], "text": "shift"],
            ["action": "key", "text": "ctrl+a Return", "repeat": 2],
            ["action": "scroll", "coordinate": [10, 10], "scroll_direction": "down", "scroll_amount": 2],
            ["action": "left_click_drag", "start_coordinate": [1, 1], "coordinate": [9, 9]],
            ["action": "triple_click", "coordinate": [5, 5]],
        ])

        #expect(result["isError"] == nil, "\(text(result))")
        #expect(
            control.performed == [
                .click(at: DisplayPoint(x: 100, y: 200), button: .left, count: 1, modifiers: [.shift]),
                .press(Keystroke(.a, modifiers: [.control])), .press(Keystroke(.return)),
                .press(Keystroke(.a, modifiers: [.control])), .press(Keystroke(.return)),
                .scroll(at: DisplayPoint(x: 10, y: 10), deltaX: 0, deltaY: 2, modifiers: []),
                .drag(path: [DisplayPoint(x: 1, y: 1), DisplayPoint(x: 9, y: 9)], button: .left, modifiers: []),
                .click(at: DisplayPoint(x: 5, y: 5), button: .left, count: 3, modifiers: []),
            ])
        #expect(text(result).contains("Verified: The screen changed"), "\(text(result))")
    }

    @Test func takesOpenAIsActions() async throws {
        try await startMachine()

        _ = try await act([
            ["action": "click", "x": 10, "y": 20, "button": "wheel", "keys": ["CTRL"]],
            ["action": "keypress", "keys": ["CTRL", "C"]],
            ["action": "scroll", "x": 3, "y": 4, "scroll_x": 0, "scroll_y": -250],
            ["action": "drag", "path": [["x": 1, "y": 1], ["x": 2, "y": 2], ["x": 3, "y": 3]]],
            ["action": "move", "x": 7, "y": 8],
        ])

        #expect(
            control.performed == [
                .click(at: DisplayPoint(x: 10, y: 20), button: .middle, count: 1, modifiers: [.control]),
                .press(Keystroke(.c, modifiers: [.control])),
                .scroll(at: DisplayPoint(x: 3, y: 4), deltaX: 0, deltaY: -2.5, modifiers: []),
                .drag(
                    path: [DisplayPoint(x: 1, y: 1), DisplayPoint(x: 2, y: 2), DisplayPoint(x: 3, y: 3)], button: .left,
                    modifiers: []),
                .move(to: DisplayPoint(x: 7, y: 8)),
            ])
    }

    @Test func takesGeminisActionsOnItsGrid() async throws {
        try await startMachine()

        _ = try await act(
            [
                ["action": "click", "x": 500, "y": 500],
                ["action": "drag_and_drop", "start_x": 0, "start_y": 0, "end_x": 100, "end_y": 100],
                ["action": "hotkey", "keys": ["control", "s"]],
                ["action": "key_down", "key": "Shift"], ["action": "key_up", "key": "Shift"],
                ["action": "type", "text": "hi", "press_enter": true],
                ["action": "scroll", "x": 500, "y": 500, "direction": "up", "magnitude_in_pixels": 300],
                ["action": "mouse_down", "x": 10, "y": 10], ["action": "mouse_up", "x": 20, "y": 10],
            ], ["coordinate_space": "normalized_1000"])

        #expect(
            control.performed == [
                .click(at: DisplayPoint(x: 512, y: 384), button: .left, count: 1, modifiers: []),
                .drag(path: [DisplayPoint(x: 0, y: 0), DisplayPoint(x: 102, y: 76)], button: .left, modifiers: []),
                .press(Keystroke(.s, modifiers: [.control])), .keyDown(.shift), .keyUp(.shift), .type("hi"),
                .press(Keystroke(.return)),
                .scroll(at: DisplayPoint(x: 512, y: 384), deltaX: 0, deltaY: -3, modifiers: []),
                .buttonDown(.left, at: DisplayPoint(x: 10, y: 7)), .buttonUp(.left, at: DisplayPoint(x: 20, y: 7)),
            ])
    }

    @Test(arguments: [
        (JSONValue.object(["coordinate_space": "screenshot", "screenshot_width": 512]), DisplayPoint(x: 200, y: 100)),
        (JSONValue.object(["coordinate_space": "normalized_1000"]), DisplayPoint(x: 102, y: 38)),
    ])
    func mapsOtherCoordinateSpaces(space: JSONValue, expected: DisplayPoint) async throws {
        try await startMachine()

        _ = try await act([["action": "mouse_move", "coordinate": [100, 50]]], try #require(space.objectValue))

        #expect(control.performed == [.move(to: expected)])
    }

    // A display macOS draws nothing of: the actions go, and the check says it cannot see the screen (ADR-0071).
    // open_window reaches the worker through the job and osmatesd (ADR-0071).
    @Test func startsAMachineWithItsWindowClosed() async throws {
        let machine = try await harness.supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        _ = try await harness.callTool("vm_start", ["name": "dev", "open_window": false, "wait_seconds": 0])
        #expect(await harness.launcher.untilLaunches(1))

        let assignment = try await harness.supervisor.checkIn(machine.id, worker: 9, control: control)
        #expect(!assignment.opensWindow)
    }

    // ADR-0237: recovery reaches osmatesd, whose refusals say the same as the command line's; a wait for the agent
    // there is refused before anything starts.
    @Test func startsInRecoveryOnlyAMacOSMachineAndWaitsForNoAgent() async throws {
        _ = try await harness.supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))

        let linux = try await harness.callTool("vm_start", ["name": "dev", "recovery": true, "wait_seconds": 1])
        #expect(linux["isError"] == true)
        #expect(
            text(linux).contains("dev runs Linux, and only a macOS machine starts in macOS Recovery."), "\(text(linux))"
        )
        let agent = try await harness.callTool(
            "vm_start", ["name": "dev", "recovery": true, "wait_for": "agent", "wait_seconds": 1])
        #expect(agent["isError"] == true)
        #expect(text(agent).contains("guest agent doesn't run in macOS Recovery"))
        #expect(try await harness.supervisor.virtualMachines().allSatisfy { $0.state != .starting })
    }

    // ADR-0237: once the guest restarted into macOS, its agent answers.
    @Test func vmInfoSaysTheRunStartedInRecovery() {
        let machine = MachineConfiguration(
            name: "mac", operatingSystem: .macOS, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30, network: nil,
            account: GuestAccount(user: "me"))
        var info = MachineInfo(
            status: VirtualMachineStatus(id: machine.id, name: "mac", state: .running), configuration: machine)
        info.startedInRecovery = true
        info.agent = GuestAgentStatus(problem: "The guest agent has not answered yet.")
        #expect(
            VirtualMachineToolbox.describe(info).description.contains(
                "This run started in macOS Recovery, where the guest agent doesn't run."))

        info.agent = GuestAgentStatus(identity: FakeGuestAgent.identity(system: .macOS))
        let restarted = VirtualMachineToolbox.describe(info).description
        #expect(restarted.contains("This run started in macOS Recovery."))
        #expect(!restarted.contains("where the guest agent doesn't run"))
    }

    @Test func saysWhenItCannotSeeTheScreen() async throws {
        try await startMachine()
        let reason = "macOS drew no frame of alpine's window for 9 s: the Mac's displays are asleep."
        control.undrawn = reason

        let result = try await act([["action": "type", "text": "ok"]])

        #expect(result["isError"] != true)
        #expect(
            text(result)
                == "Performed 1 action(s) on alpine. Unverified: The input was sent; OSMates cannot see the screen to "
                + "check it: \(reason)")
        #expect(control.performed == [.type("ok")])
    }

    @Test func aScreenshotSaysWhyItCannotBeTaken() async throws {
        try await startMachine()
        let reason = "macOS drew no frame of alpine's window for 9 s: the Mac's displays are asleep."
        control.failScreenshots(with: ServiceError.displayNotDrawn(reason))

        let result = try await harness.callTool("screen_capture", ["vm": "alpine"])

        #expect(result["isError"] == true)
        #expect(text(result).contains(reason))
    }

    // Anthropic's batches: stop at the first failure, with its exact words for the rest.
    @Test func stopsAtTheFirstFailingAction() async throws {
        try await startMachine()

        let result = try await act([
            ["action": "type", "text": "ok"], ["action": "mouse_move", "coordinate": [5000, 10]],
            ["action": "type", "text": "no"],
        ])

        #expect(result["isError"] == true)
        #expect(text(result).contains("Not executed: an earlier computer action in this turn failed."))
        #expect(control.performed == [.type("ok")])
    }

    // ADR-0066: every action is read before any runs.
    @Test func aMalformedActionPerformsNone() async throws {
        try await startMachine()

        let result = try await act([
            ["action": "type", "text": "ok"], ["action": "left_click", "coordinate": [10, 10]], ["action": "teleport"],
        ])

        #expect(result["isError"] == true)
        #expect(text(result) == "Action 3 of 3 failed: \"teleport\" is not a supported action. Nothing was performed.")
        #expect(control.performed.isEmpty)
    }

    // ADR-0066: a call types for at most 30 seconds in all, refused before anything is typed.
    @Test func aCallTypesForAtMostThirtySeconds() async throws {
        try await startMachine()
        let half = JSONValue.string(String(repeating: "Aa", count: 300))

        let result = try await act([["action": "type", "text": half], ["action": "type", "text": half]])

        #expect(result["isError"] == true)
        #expect(text(result).hasPrefix("Action 1 of 2 failed: Typing this takes 36 s"), "\(text(result))")
        #expect(text(result).hasSuffix("Nothing was performed."))
        #expect(control.performed.isEmpty)
    }

    // A held key and a click's modifiers count toward the bound too, at the pointer as anywhere.
    @Test func heldKeysAndModifiersCountTowardTheBound() async throws {
        try await startMachine()
        let typed = JSONValue.string(String(repeating: "Aa", count: 499) + "aa")

        let held = try await act([
            ["action": "type", "text": typed], ["action": "hold_key", "text": "shift+a", "duration": 1],
        ])
        let clicked = try await act([
            ["action": "type", "text": typed], ["action": "left_click", "text": "ctrl+shift"],
        ])

        for result in [held, clicked] {
            #expect(result["isError"] == true)
            #expect(text(result).hasPrefix("Action 1 of 2 failed: Typing this takes 30.02 s"), "\(text(result))")
        }
        #expect(control.performed.isEmpty)
    }

    @Test func clicksAndReportsWhereThePointerIs() async throws {
        try await startMachine()

        let result = try await act([["action": "cursor_position"], ["action": "wait", "duration": 0]])

        #expect(text(result).contains("The pointer has not been placed yet."))
        #expect(control.performed.isEmpty)
        #expect(!text(result).contains("Verified"), "nothing was typed or clicked")
    }

    @Test func reportsInputOutsideTheDisplayAsAToolError() async throws {
        try await startMachine()

        let result = try await act([["action": "mouse_move", "coordinate": [5000, 10]]])

        #expect(result["isError"] == true)
    }

    // MARK: - Screen

    // Codex shows the model only structured content when there is some, so images come with text alone.
    @Test func scalesScreenshotsAndPutsEverythingInText() async throws {
        try await startMachine()

        let result = try await harness.callTool("screen_capture", ["vm": "alpine", "max_long_edge": 512])

        #expect(result["structuredContent"] == nil)
        #expect(result["content"]?.arrayValue?.first?["mimeType"] == "image/jpeg")
        let description = text(result)
        #expect(description.contains("frame_id 5e0c9b21-1") && description.contains("512 x 384"))
        #expect(description.contains("screenshot_width 512"))
    }

    @Test func zoomsIntoARegion() async throws {
        try await startMachine()

        let result = try await harness.callTool(
            "screen_capture", ["vm": "alpine", "region": [100, 100, 356, 228], "format": "png"])

        #expect(text(result).contains("256 x 128 pixels"))
        #expect(text(result).contains("zooms into display pixels (100, 100) to (356, 228)"))
    }

    @Test func waitsForTheScreen() async throws {
        try await startMachine()

        let result = try await harness.callTool(
            "screen_wait", ["vm": "alpine", "until": "stable", "screenshot": false, "timeout_seconds": 1])

        #expect(result["structuredContent"]?["satisfied"] == true)
        #expect(result["structuredContent"]?["frameId"] == "5e0c9b21-1")
        #expect(text(result).contains("frame_id 5e0c9b21-1"))
    }

    @Test func readsTheScreensTextWithBoxesInTheCallsCoordinates() async throws {
        try await startMachine()

        let result = try await harness.callTool(
            "screen_text", ["vm": "alpine", "coordinate_space": "screenshot", "screenshot_width": 512])

        #expect(text(result).contains("Save  [50, 100, 90, 110]"))
        #expect(result["structuredContent"]?["lines"]?["guestData"]?.arrayValue?.first?["box"] == [50, 100, 90, 110])
    }

    @Test func refusesScreenArgumentsBeforeTheWork() async throws {
        try await startMachine()
        let edge = "max_long_edge must be between 256 and 2576."

        let waited = try await harness.callTool(
            "screen_wait", ["vm": "alpine", "timeout_seconds": 30, "max_long_edge": 9999])
        let captured = try await harness.callTool("screen_capture", ["vm": "alpine", "format": "gif"])
        let read = try await harness.callTool(
            "screen_text", ["vm": "alpine", "region": [0, 0, 100, 100], "coordinate_space": "screenshot"])
        let acted = try await act(
            [["action": "left_click", "coordinate": [10, 10]], ["action": "screenshot"]], ["max_long_edge": 9999])

        let refusals = [
            edge, "format must be jpeg or png.", "coordinate_space screenshot needs screenshot_width.", edge,
        ]
        for (result, refusal) in zip([waited, captured, read, acted], refusals) {
            #expect(result["isError"] == true)
            #expect(text(result) == refusal)
        }
        #expect(control.displayWaits.isEmpty)
        #expect(control.screenshots == 0)
        #expect(control.performed.isEmpty)
    }

    @Test func typesOrPastesText() async throws {
        try await startMachine()

        let typed = try await harness.callTool("type_text", ["vm": "alpine", "text": "hello", "submit": true])
        let pasted = try await harness.callTool("type_text", ["vm": "alpine", "text": "xin chào"])

        #expect(typed["structuredContent"]?["method"] == "keys")
        #expect(pasted["structuredContent"]?["method"] == "paste")
        #expect(control.performed == [.type("hello"), .press(Keystroke(.return)), .paste("xin chào")])
        #expect(text(pasted).contains("Verified"))
    }

    // ADR-0066: auto pastes what would type for more than 30 seconds, with the Return after it.
    @Test func autoPastesTextThatWouldTypeForMoreThanThirtySeconds() async throws {
        try await startMachine()
        let longer = String(repeating: "Aa", count: 501)
        let fits = String(repeating: "Aa", count: 500)

        let pasted = try await harness.callTool("type_text", ["vm": "alpine", "text": .string(longer)])
        let submitted = try await harness.callTool(
            "type_text", ["vm": "alpine", "text": .string(fits), "submit": true])
        let typed = try await harness.callTool("type_text", ["vm": "alpine", "text": .string(fits)])

        #expect(pasted["structuredContent"]?["method"] == "paste")
        #expect(submitted["structuredContent"]?["method"] == "paste")
        #expect(typed["structuredContent"]?["method"] == "keys")
        #expect(control.performed == [.paste(longer), .paste(fits), .press(Keystroke(.return)), .type(fits)])
    }

    // A macOS guest under an input method, or on a layout this Mac lacks, refuses before any key; auto pastes it
    // (ADR-0125).
    @Test func typeTextAutoPastesWhatTheLayoutRefuses() async throws {
        try await startMachine()
        control.refuseTyping(.inputMethod("com.apple.inputmethod.Kotoeri.RomajiTyping.Japanese"))

        let pasted = try await harness.callTool("type_text", ["vm": "alpine", "text": "hello"])
        let refused = try await harness.callTool("type_text", ["vm": "alpine", "text": "hello", "method": "keys"])

        #expect(pasted["structuredContent"]?["method"] == "paste")
        #expect(control.performed == [.paste("hello")])
        #expect(refused["isError"] == true)
        #expect(text(refused).contains("input method"), "\(text(refused))")
    }

    @Test func refusesKeysThatWouldTypeForMoreThanThirtySeconds() async throws {
        try await startMachine()

        let result = try await harness.callTool(
            "type_text", ["vm": "alpine", "text": .string(String(repeating: "Aa", count: 501)), "method": "keys"])

        #expect(result["isError"] == true)
        #expect(text(result).contains("Typing this takes 30.06 s"), "\(text(result))")
        #expect(control.performed.isEmpty)
    }

    @Test func aPasteWhileSignedOutSaysSo() async throws {
        try await startMachine()
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)

        let result = try await harness.callTool("type_text", ["vm": "alpine", "text": "xin chào"])

        #expect(result["isError"] == true)
        #expect(text(result).contains("vm_sign_in"), "\(text(result))")
        #expect(control.guest.clipboard.isEmpty && control.performed.isEmpty)
    }

    // MARK: - Guest

    @Test func runsAProgramAsAJobAndAnswersWithinTheWait() async throws {
        try await startMachine()

        let result = try await harness.callTool(
            "vm_exec", ["vm": "alpine", "argv": ["false", "x"], "user": "me", "timeout_seconds": 5])

        #expect(result["isError"] == nil)
        #expect(result["structuredContent"]?["exitCode"] == 2)
        #expect(result["structuredContent"]?["stdout"]?["guestData"] == "false x")
        #expect(result["structuredContent"]?["stdout"]?["shown"] == 7)
        #expect(result["structuredContent"]?["stderr"]?["guestData"] == "me")
        #expect(
            text(result).contains("\n<guest-data source=\"stdout\" bytes=\"7\" shown=\"7\">\nfalse x\n</guest-data>"))
        #expect(result["structuredContent"]?["verification"]?["status"] == "verified")
        #expect(text(result).hasPrefix("Run false x in alpine: it exited with status 2."))
        #expect(control.guest.commands.first?.timeout == .seconds(5))
    }

    @Test func runsAProgramOnTheDesktopAsTheArchitectureAsked() async throws {
        try await startMachine()

        let result = try await harness.callTool(
            "vm_exec", ["vm": "alpine", "argv": ["winver.exe"], "desktop": true, "architecture": "x64"])
        let unknown = try await harness.callTool(
            "vm_exec", ["vm": "alpine", "argv": ["winver.exe"], "architecture": "x86"])

        #expect(result["isError"] == nil, "\(text(result))")
        #expect(control.guest.commands.first?.runsOnDesktop == true)
        #expect(control.guest.commands.first?.architecture == .x64)
        #expect(unknown["isError"] == true)
        #expect(text(unknown).contains("architecture must be arm64 or x64"))
        #expect(control.guest.commands.count == 1)
    }

    @Test func aProgramOnTheDesktopNeedsSomeoneSignedIn() async throws {
        try await startMachine()
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)

        let result = try await harness.callTool(
            "vm_exec", ["vm": "alpine", "argv": ["winver.exe"], "desktop": true])

        #expect(result["isError"] == true)
        #expect(text(result).contains("vm_sign_in"), "\(text(result))")
        #expect(control.guest.commands.isEmpty)
    }

    @Test func refusesAWaitPastThirtySecondsBeforeTheProgramStarts() async throws {
        try await startMachine()

        for background in [false, true] {
            let result = try await harness.callTool(
                "vm_exec",
                ["vm": "alpine", "argv": ["echo", "hi"], "background": .bool(background), "wait_seconds": 31])
            #expect(result["isError"] == true)
            #expect(text(result) == "wait_seconds must be between 0 and 30; follow longer work with job_status.")
        }
        #expect(control.guest.commands.isEmpty)
        #expect(try await harness.jobs.jobs().isEmpty)
    }

    @Test func startsABackgroundJobAndReadsItsOutput() async throws {
        try await startMachine()

        let started = try await harness.callTool(
            "vm_exec", ["vm": "alpine", "argv": ["echo", "hi"], "background": true])
        let job = try #require(started["structuredContent"]?["job"]?.stringValue)
        let status = try await harness.callTool("job_status", ["job": .string(job), "wait_seconds": 5])
        let output = try await harness.callTool("job_output", ["job": .string(job), "offset": 5])

        #expect(text(started).contains(job))
        #expect(status["structuredContent"]?["stdout"]?["guestData"] == "echo hi")
        #expect(output["structuredContent"]?["data"]?["guestData"] == "hi")
        #expect(output["structuredContent"]?["nextOffset"] == 7)
        #expect(output["structuredContent"]?["end"] == true)
    }

    // A cancelled job's status fails with jobCancelled and keeps the job and its state (ADR-0130).
    @Test func aCancelledJobsStatusSaysSo() async throws {
        try await startMachine()
        control.guest.endless = ["count"]
        let started = try await harness.callTool("vm_exec", ["vm": "alpine", "argv": ["count"], "background": true])
        let job = try #require(started["structuredContent"]?["job"])
        _ = try await harness.callTool("job_cancel", ["job": job])

        var status = JSONValue.null
        for _ in 0..<20 where status["structuredContent"]?["state"] != "cancelled" {
            status = try await harness.callTool("job_status", ["job": job, "wait_seconds": 1])
        }

        #expect(status["isError"] == true)
        let fields = try #require(status["structuredContent"])
        #expect(fields["job"] == job)
        #expect(fields["state"] == "cancelled")
        #expect(fields["error"]?["code"] == "jobCancelled")
        #expect(fields["error"]?["kind"] == "failed")
    }

    @Test func writesGuestFilesAndVerifiesThem() async throws {
        try await startMachine()

        let result = try await harness.callTool(
            "vm_write_file", ["vm": "alpine", "path": "/etc/motd", "content": "hello", "mode": "0600"])

        #expect(result["isError"] == nil)
        #expect(result["structuredContent"]?["verification"]?["status"] == "verified")
        #expect(control.guest[file: "/etc/motd"] == Data("hello".utf8))
    }

    // A check that failed keeps the tool's fields and adds `error`, without a code (ADR-0130).
    @Test func aWriteThatReadsBackOtherBytesFailsWithItsFields() async throws {
        try await startMachine()
        control.guest.corrupt(writesTo: "/etc/motd")

        let result = try await harness.callTool(
            "vm_write_file", ["vm": "alpine", "path": "/etc/motd", "content": "hello"])

        #expect(result["isError"] == true)
        let fields = try #require(result["structuredContent"])
        #expect(fields["path"] == "/etc/motd")
        #expect(fields["bytes"] == 5)
        #expect(fields["verification"]?["status"] == "failed")
        #expect(fields["error"]?["kind"] == "failed")
        #expect(fields["error"]?["code"] == nil)
        #expect(fields["error"]?["message"]?.stringValue?.contains("another SHA-256") == true, "\(fields)")
    }

    @Test func readsTextAndBinaryFiles() async throws {
        try await startMachine()
        control.guest[file: "/etc/motd"] = Data("hello".utf8)
        control.guest[file: "/bin/x"] = Data([0xFF, 0xFE, 0x00, 0x01])

        let text = try await harness.callTool("vm_read_file", ["vm": "alpine", "path": "/etc/motd"])
        let binary = try await harness.callTool("vm_read_file", ["vm": "alpine", "path": "/bin/x", "max_bytes": 3])

        #expect(text["structuredContent"]?["content"]?["guestData"] == "hello")
        #expect(text["structuredContent"]?["complete"] == true)
        #expect(binary["structuredContent"]?["content"]?["encoding"] == "base64")
        #expect(
            binary["structuredContent"]?["content"]?["guestData"]
                == .string(Data([0xFF, 0xFE, 0x00]).base64EncodedString()))
        #expect(binary["structuredContent"]?["complete"] == false)
        #expect(binary["structuredContent"]?["nextOffset"] == 3)
    }

    @Test func refusesAModeThatIsNotOctal() async throws {
        try await startMachine()

        for mode in ["rwx", "+644", "-0", "+0644", "0o644", "10000"] {
            let result = try await harness.callTool(
                "vm_write_file", ["vm": "alpine", "path": "/x", "content": "", "mode": .string(mode)])

            #expect(result["isError"] == true, "\(mode)")
            #expect(text(result).contains("mode must be octal permissions"), "\(mode)")
        }
        #expect(control.guest[file: "/x"] == nil)
    }

    @Test func namesTheRunningMachinesWhenOneIsMissing() async throws {
        try await startMachine()

        let result = try await harness.callTool("screen_capture", ["vm": "windows"])

        #expect(result["isError"] == true)
        #expect(text(result).contains("alpine"))
    }

    // MARK: - Machines

    // bind_to_session asks osmatesd, which knows the session; only an agent's gate takes it (ADR-0143).
    @Test func clonesAndLeavesTheBindingToOsmatesd() async throws {
        _ = try await harness.supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))

        let bound = try await harness.callTool(
            "vm_clone", ["source": "dev", "name": "scratch", "ephemeral": true, "bind_to_session": true])
        let result = try await harness.callTool("vm_clone", ["source": "dev", "name": "scratch", "ephemeral": true])

        #expect(bound["isError"] == true && text(bound).contains("Only an agent's session binds a clone"))
        #expect(result["structuredContent"]?["isEphemeral"] == true)
        #expect(result["structuredContent"]?["owner"] == nil)
    }

    @Test func describesAMachineAndItsEvents() async throws {
        try await startMachine()

        let info = try await harness.callTool("vm_info", ["vm": "alpine"])
        let events = try await harness.callTool("vm_events", ["vm": "alpine"])

        #expect(
            text(info).contains(
                "Guest agent <guest-data>0.2.0</guest-data> (aaaaaaaa) answers: <guest-data>Fake Linux</guest-data>, "
                    + "host name <guest-data>fake</guest-data>, addresses 192.168.64.2."), "\(text(info))")
        #expect(info["structuredContent"]?["agent"]?["guest"]?["hostname"]?["guestData"] == "fake")
        #expect(info["structuredContent"]?["agent"]?["identity"]?["version"]?["guestData"] == "0.2.0")
        #expect(text(info).contains("Display 1024 x 768"))
        #expect(text(events).contains("#2") && text(events).contains("running"))
        #expect(text(events).contains("after 2"))
    }

    // A machine from a spec file stays nameable once it has stopped (ADR-0035).
    @Test func describesAStoppedMachineAndItsEventsByName() async throws {
        try await startMachine()
        let id = try #require(try await harness.supervisor.virtualMachines().first?.id)
        try await harness.supervisor.report(.stopped, detail: nil, for: id)

        let info = try await harness.callTool("vm_info", ["vm": "alpine"])
        let events = try await harness.callTool("vm_events", ["vm": "alpine"])
        let resource = try #require(
            try await harness.modern(1, "resources/read", ["uri": "osmates://alpine/events"])["result"])

        #expect(text(info).contains("stopped"), "\(text(info))")
        #expect(text(events).contains("#3") && text(events).contains("stopped"), "\(text(events))")
        #expect(resource["contents"]?.arrayValue?.first?["text"]?.stringValue?.contains("stopped") == true)
    }

    // The worker puts the app's build of the agent in place first, and says why it uses none (ADR-0040).
    @Test func describesTheAgent() async throws {
        try await startMachine()
        let old = FakeGuestAgent.identity(FakeGuestAgent.build(0x01))

        control.reportedAgentStatus = GuestAgentStatus(
            identity: old, update: .updating(to: "0.2.0 (aaaaaaaa)"),
            problem: "The guest agent is being updated from \(old) to 0.2.0 (aaaaaaaa).")
        let updating = text(try await harness.callTool("vm_info", ["vm": "alpine"]))
        control.reportedAgentStatus = GuestAgentStatus(
            identity: old, update: .failed(reason: "Defender blocked it"),
            problem: "The guest agent \(old) could not be updated to the app's 0.2.0 (aaaaaaaa), so it serves no "
                + "requests: \(guest: "Defender blocked it"). Starting the machine again tries again.")
        let refused = text(try await harness.callTool("vm_info", ["vm": "alpine"]))

        #expect(
            updating.contains(
                "Guest agent: updating from <guest-data>0.2.0</guest-data> (01010101) to the app's 0.2.0 (aaaaaaaa)."))
        #expect(
            refused.contains(
                "Guest agent: The guest agent <guest-data>0.2.0</guest-data> (01010101) could not be updated"))
        #expect(refused.contains("<guest-data>Defender blocked it</guest-data>"))
    }

    // macOS says whether OSMates Agent may use accessibility features, read live from its helper, and where the
    // guest's version lists it (ADR-0081).
    @Test func describesTheAccessibilityPermission() async throws {
        try await startMachine()
        let info = { try await self.text(self.harness.callTool("vm_info", ["vm": "alpine"])) }
        func guest(_ system: String) -> GuestInfo {
            GuestInfo(hostname: "mac", operatingSystem: system, kernel: "Darwin", addresses: [])
        }
        func session(allowed: Bool) -> GuestSessionState {
            GuestSessionState(isGraphical: true, user: "me", isAccessibilityAllowed: allowed)
        }

        control.reportedAgentStatus = GuestAgentStatus(guest: guest("macOS 27.2"), session: session(allowed: false))
        let notAllowed = try await info()
        control.reportedAgentStatus = GuestAgentStatus(guest: guest("macOS 26.4"), session: session(allowed: false))
        let older = try await info()
        control.reportedAgentStatus = GuestAgentStatus(session: session(allowed: false))
        let unknown = try await info()
        control.reportedAgentStatus = GuestAgentStatus(guest: guest("macOS 27.2"), session: session(allowed: true))
        let allowed = try await info()
        control.reportedAgentStatus = GuestAgentStatus(
            session: GuestSessionState(isGraphical: true, user: "me", isLocked: false))
        let windows = try await info()

        #expect(
            notAllowed.contains(
                "Accessibility: not allowed yet; a person allows OSMates Agent in the machine's System Settings > "
                    + "Privacy & Security > Device Control and Data Access."), "\(notAllowed)")
        #expect(
            older.contains("in the machine's System Settings > Privacy & Security > Accessibility."), "\(older)")
        #expect(
            unknown.contains(
                "in the machine's System Settings > Privacy & Security > Device Control and Data Access (Accessibility "
                    + "before macOS 27)."), "\(unknown)")
        #expect(allowed.contains("Accessibility: allowed."), "\(allowed)")
        #expect(!windows.contains("Accessibility"), "\(windows)")
        #expect(notAllowed.contains("Screen: <guest-data>me</guest-data> is signed in"))
    }

    // ADR-0076: whole percents and watts to a tenth, after the screen; no line without activity.
    @Test func describesActivity() async throws {
        let activity = MachineActivity(
            elapsed: .milliseconds(5_020), guestCPUs: 4, guestBusy: 0.034, macCPU: 0.123, watts: 0.42)
        #expect(
            VirtualMachineToolbox.describe(activity).description
                == "In the last 5 s the guest's 4 CPUs were 3% busy, and the machine took 12% CPU and 0.4 W on the Mac."
        )
        var untold = activity
        untold.watts = nil
        untold.guestCPUs = 1
        #expect(
            VirtualMachineToolbox.describe(untold).description
                == "In the last 5 s the guest's CPU was 3% busy, and the machine took 12% CPU on the Mac.")
        // Before macOS 27 the engine counts no time at WFI (ADR-0221).
        var macSide = activity
        macSide.guestBusy = nil
        #expect(
            VirtualMachineToolbox.describe(macSide).description
                == "In the last 5 s the machine took 12% CPU and 0.4 W on the Mac. The guest's own CPU time needs "
                + "macOS 27 or later.")

        try await startMachine()
        #expect(!text(try await harness.callTool("vm_info", ["vm": "alpine"])).contains("In the last"))
        control.activityResult = activity
        let result = try await harness.callTool("vm_info", ["vm": "alpine"])
        let lines = text(result).split(separator: "\n").map(String.init)
        let line = try #require(lines.firstIndex { $0.hasPrefix("In the last 5 s") })
        let display = try #require(lines.firstIndex { $0.hasPrefix("Display ") })
        #expect(line > display)
        #expect(result["structuredContent"]?["activity"]?["guestCPUs"] == 4)
    }

    // ADR-0149: the worker's line after the activity; over budget, the stop that gives memory back is a step.
    static func memory(_ engine: VirtualMachineEngineKind, footprint: UInt64, over: Bool) -> MachineMemory {
        let boot: BootMethod =
            engine == .hypervisor
            ? .firmware(FirmwareBoot(code: URL(filePath: "/code.fd"), variables: URL(filePath: "/vars.fd")))
            : .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/Image"), commandLine: ""))
        let spec = VirtualMachineSpec(name: "alpine", cpuCount: 1, memorySize: 4 << 30, boot: boot)
        return MachineMemory(footprint: footprint, peak: footprint, budget: MemoryBudget(for: spec), isOverBudget: over)
    }

    @Test func describesMemory() async throws {
        try await startMachine()
        #expect(!text(try await harness.callTool("vm_info", ["vm": "alpine"])).contains("Memory:"))
        for memory in [
            Self.memory(.virtualization, footprint: 84 << 20, over: false),
            Self.memory(.hypervisor, footprint: (4 << 30) + (300 << 20), over: false),
        ] {
            control.memoryResult = memory
            let lines = text(try await harness.callTool("vm_info", ["vm": "alpine"])).split(separator: "\n")
                .map(String.init)
            #expect(lines.contains(memory.text), "\(lines)")
            let display = try #require(lines.firstIndex { $0.hasPrefix("Display ") })
            let line = try #require(lines.firstIndex(of: memory.text))
            #expect(line > display)
        }
    }

    @Test func infoOfAMachineOverItsBudgetNamesTheStop() async throws {
        try await startMachine()
        let over = Self.memory(.virtualization, footprint: 600 << 20, over: true)
        control.memoryResult = over
        let result = try await harness.callTool("vm_info", ["vm": "alpine"])
        let shown = text(result)
        #expect(shown.contains(over.text), "\(shown)")
        #expect(shown.contains("To shut down alpine, call vm_stop with"), "\(shown)")
        #expect(result["structuredContent"]?["memory"]?["isOverBudget"] == true)
        #expect(result["structuredContent"]?["memory"]?["budget"]?["bytes"] == .number(Double(512 << 20)))
    }

    @Test func infoWithinBudgetNamesNoStop() async throws {
        try await startMachine()
        control.memoryResult = Self.memory(.virtualization, footprint: 84 << 20, over: false)
        let result = try await harness.callTool("vm_info", ["vm": "alpine"])
        #expect(!text(result).contains("vm_stop"), "\(text(result))")
        #expect(result["structuredContent"]?["memory"]?["isOverBudget"] == false)
    }

    // MARK: - Display (ADR-0044)

    // A Windows machine on the engine, from a spec file.
    func startWindows() async throws {
        var spec = VirtualMachineSpec(
            name: "win", cpuCount: 4, memorySize: 4 << 30,
            boot: .firmware(
                FirmwareBoot(
                    code: URL(filePath: "/win/firmware.fd"), variables: URL(filePath: "/win/nvram"),
                    processor: .standard)),
            disks: [DiskSpec(image: URL(filePath: "/win/disk.img"))],
            display: DisplaySpec(width: 2880, height: 1800, scale: 2), guestSystem: .windows)
        spec.id = VirtualMachineID()
        _ = try await harness.supervisor.start(spec)
        _ = try await harness.supervisor.checkIn(spec.id, worker: 7, control: control)
        try await harness.supervisor.report(.running, detail: nil, for: spec.id)
    }

    @Test func resizesAndSaysWhetherItShowed() async throws {
        try await startWindows()

        let result = try await harness.callTool("vm_resize", ["vm": "win", "width": 2560, "height": 1600])

        #expect(result["isError"] == nil, "\(text(result))")
        #expect(text(result).contains("Verified: The display shows 2560 x 1600."), "\(text(result))")
        #expect(text(result).contains("screen_wait until stable, then take a new screenshot"))
        #expect(control.displayResizes == [DisplaySpec(width: 2560, height: 1600, scale: 2)], "the machine's scale")
        #expect(result["structuredContent"]?["verification"]?["status"] == "verified")
    }

    // A Windows machine's apps alone through its worker, and the reason it gives when it keeps the desktop (ADR-0249
    // point 2).
    @Test func showsAWindowsMachinesAppsAloneOrSaysWhyNot() async throws {
        try await startWindows()
        control.seamless.withLock { $0 = SeamlessState(machine: "win", on: false, windows: 3, apps: 2) }

        let shown = try await harness.callTool("vm_apps_only", ["vm": "win", "on": true])

        #expect(shown["isError"] == nil, "\(text(shown))")
        #expect(text(shown) == "win shows its apps alone, in Mac windows of their own: 3 windows of 2 apps.")
        #expect(shown["structuredContent"]?["appsOnly"]?["on"] == true)
        control.seamlessRefusal.withLock { $0 = "Nobody is signed in." }
        let refused = try await harness.callTool("vm_apps_only", ["vm": "win", "on": true])
        #expect(text(refused).contains("keeps its desktop in its window: Nobody is signed in."), "\(text(refused))")
        #expect(control.seamlessRequests.withLock { $0.map(\.on) } == [true, true])
    }

    @Test func refusesTheAppsAloneOfAMachineThatIsNotWindowsOnTheEngine() async throws {
        try await startMachine()

        let result = try await harness.callTool("vm_apps_only", ["vm": "alpine", "on": true])

        #expect(result["isError"] == true)
        #expect(control.seamlessRequests.withLock { $0 }.isEmpty)
    }

    @Test func saysWhenTheChangeWaitsForTheDesktop() async throws {
        try await startWindows()
        control.displayOutcomes = [.pending(reason: .noDesktop)]

        let result = try await harness.callTool("vm_resize", ["vm": "win", "width": 2560, "height": 1600])

        #expect(result["isError"] == nil)
        #expect(text(result).contains("Unverified") && text(result).contains("no user's desktop is on the screen"))
    }

    @Test func saysWhenTheScaleWaitsForASignIn() async throws {
        try await startWindows()
        control.guestDisplay = GuestDisplayState(width: 2880, height: 1800, dpi: 96, scale: 2)

        let result = try await harness.callTool(
            "vm_resize", ["vm": "win", "width": 2880, "height": 1800, "scale": 2])

        #expect(text(result).contains("Windows draws at 100%; 200% applies when the user signs in next."))
    }

    @Test func refusesAResizeOutsideTheRule() async throws {
        try await startWindows()

        let result = try await harness.callTool("vm_resize", ["vm": "win", "width": 1920, "height": 1200])

        #expect(result["isError"] == true, "1920 x 1200 at 200% is below 1024 x 720 points")
        #expect(control.displayResizes.isEmpty)
    }

    // Coordinates are of what the display shows now.
    @Test func coordinatesFollowTheShownSize() async throws {
        try await startWindows()
        _ = try await harness.callTool("vm_resize", ["vm": "win", "width": 2560, "height": 1600])

        _ = try await harness.callTool(
            "input_actions",
            [
                "vm": "win", "coordinate_space": "normalized_1000",
                "actions": [["action": "mouse_move", "coordinate": [500, 500]]],
            ])

        #expect(control.performed == [.move(to: DisplayPoint(x: 1280, y: 800))])
    }

    // ADR-0048: a Virtualization.framework machine resizes; one of no system takes no scale, which only Windows, macOS
    // and Linux have (ADR-0157); a guest that keeps its mode fails it.
    @Test func resizeOfAVirtualizationMachineSaysShownOrKept() async throws {
        try await startMachine()
        let kept = "The guest keeps its 1024 x 768 mode: its system chooses the mode itself."
        control.displayOutcomes = [.shown, .failed(reason: kept)]

        let shown = try await harness.callTool("vm_resize", ["vm": "alpine", "width": 1280, "height": 800])
        let refused = try await harness.callTool(
            "vm_resize", ["vm": "alpine", "width": 1280, "height": 800, "scale": 2])
        let failed = try await harness.callTool("vm_resize", ["vm": "alpine", "width": 1600, "height": 1000])

        #expect(shown["isError"] == nil, "\(text(shown))")
        #expect(text(shown).contains("Verified: The display shows 1280 x 800."), "\(text(shown))")
        #expect(!text(shown).contains("Windows"), "\(text(shown))")
        #expect(refused["isError"] == true && text(refused).contains("other machines use 1"), "\(text(refused))")
        #expect(failed["isError"] == true, "\(text(failed))")
        #expect(failed["structuredContent"]?["result"] != nil, "a failed check keeps the tool's fields")
        #expect(failed["structuredContent"]?["verification"]?["status"] == "failed")
        #expect(text(failed).contains("could not change to 1600 x 1000: \(kept)"), "\(text(failed))")
        #expect(
            control.displayResizes == [DisplaySpec(width: 1280, height: 800), DisplaySpec(width: 1600, height: 1000)])
    }

    @Test func vmInfoShowsTheScale() async throws {
        try await startWindows()
        control.guestDisplay = GuestDisplayState(width: 2880, height: 1800, dpi: 96, scale: 2)
        _ = try await harness.callTool("vm_resize", ["vm": "win", "width": 2880, "height": 1800])

        let info = text(try await harness.callTool("vm_info", ["vm": "win"]))

        #expect(info.contains("Display 2880 x 1800 at scale 2"), "\(info)")
        #expect(info.contains("Windows draws at 100%; 200% applies when the user signs in next."))
    }

    // MARK: - Profiles

    @Test func aReadOnlyProfileListsAndTakesOnlyReadOnlyTools() async throws {
        let readOnly = Harness(control: control, profile: .readOnly)

        let tools = try #require(try await readOnly.modern(1, "tools/list")["result"]?["tools"]?.arrayValue)
        let call = try await readOnly.modern(2, "tools/call", ["name": "vm_stop", "arguments": ["vm": "alpine"]])

        let names = Set(tools.compactMap { $0["name"]?.stringValue })
        #expect(tools.allSatisfy { $0["annotations"]?["readOnlyHint"] == true })
        #expect(names.contains("screen_capture") && !names.contains("vm_stop"))
        #expect(call["error"]?["code"] == -32602, "a tool outside the profile is unknown")
    }

    // vm_run and job_status name the throwaway clone's id, by which vm_logs reads its egress log once it is gone
    // (ADR-0086).
    @Test func runNamesItsMachine() async throws {
        let clone = VirtualMachineID()
        let jobs = FinishedJobs(
            result: .run(
                RunResult(
                    clone: "alpine-run-1", machine: clone, exit: GuestProcessState(isRunning: false, exitCode: 0),
                    copiedOut: [])))
        let toolbox = VirtualMachineToolbox(
            service: harness.supervisor, jobs: jobs, recognizer: FakeTextRecognizer(),
            openFile: Harness.openFile, openSource: { HandedSource(try Harness.openFile($0)) })

        let run = await toolbox.call("vm_run", arguments: ["source": "alpine", "argv": ["true"]], context: .init())
        guard case .result(let ran) = run else {
            Issue.record("\(run)")
            return
        }
        let status = await toolbox.call(
            "job_status", arguments: ["job": .string(jobs.id.description)], context: .init())
        guard case .result(let asked) = status else {
            Issue.record("\(status)")
            return
        }
        for result in [ran, asked] {
            #expect(!result.isError)
            #expect(result.structuredContent?["machine"] == .string(clone.description))
            let text = result.content.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined()
            #expect(text.contains("Ran in clone alpine-run-1 (\(clone)), which is deleted."), "\(text)")
        }
    }

    @Test func profilesNest() {
        for tool in VirtualMachineToolbox.allTools.map(\.name) {
            if VirtualMachineToolbox.allows(.readOnly, tool) { #expect(VirtualMachineToolbox.allows(.operator, tool)) }
            #expect(VirtualMachineToolbox.allows(.full, tool))
        }
        #expect(
            !VirtualMachineToolbox.allows(.operator, "vm_create") && !VirtualMachineToolbox.allows(.operator, "vm_run"))
        #expect(
            VirtualMachineToolbox.allows(.operator, "vm_exec") && !VirtualMachineToolbox.allows(.readOnly, "vm_exec"))
        #expect(
            VirtualMachineToolbox.allows(.operator, "vm_resize")
                && !VirtualMachineToolbox.allows(.readOnly, "vm_resize"))
    }

    static func png(width: Int, height: Int) throws -> Screenshot {
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.3, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return Screenshot(png: data as Data, width: width, height: height)
    }
}

// What an agent reads when the person takes control: the action that stopped part way, those not executed, and what to
// do next (ADR-0085).
extension VirtualMachineToolboxTests {
    static var tenFortyOne: Date {
        Calendar.current.date(bySettingHour: 10, minute: 41, second: 3, of: .now) ?? .now
    }

    @Test func aTakeoverInABatchSaysWhatRanAndWhatDidNot() async throws {
        try await startMachine()
        control.refuseInput(
            with: .controlPausedByPerson(machine: "alpine", since: Self.tenFortyOne, interruptedInput: true), after: 1)

        let result = try await act([
            ["action": "left_click", "coordinate": [10, 10]], ["action": "type", "text": "hello"],
            ["action": "left_click", "coordinate": [20, 20]], ["action": "key", "text": "Return"],
        ])

        #expect(result["isError"] == true)
        #expect(
            text(result).hasPrefix(
                "Action 2 of 4 failed: The person took control of “alpine” at 10:41:03; this action stopped part way, "
                    + "and the keys and buttons it held were let go. Actions 3 to 4: Not executed"), "\(text(result))")
    }

    @Test func aHoldKeyAcrossATakeoverSaysTheKeysWereLetGo() async throws {
        try await startMachine()
        control.refuseInput(
            with: .controlPausedByPerson(machine: "alpine", since: Self.tenFortyOne, interruptedInput: false), after: 1)

        async let held = act([["action": "hold_key", "text": "shift", "duration": 0.1]])
        #expect(await clock.untilSleepers(1))
        clock.advance(by: .milliseconds(100))
        let result = try await held

        #expect(result["isError"] == true)
        #expect(text(result).contains("Keys and buttons this session held were let go."), "\(text(result))")
    }

    @Test func thePauseTextNamesTheNextStep() {
        let text = ServiceError.controlPausedByPerson(
            machine: "dev", since: Self.tenFortyOne, interruptedInput: false
        ).description

        #expect(
            text
                == "The person took control of “dev” at 10:41:03 and paused this session. Keys and buttons this "
                + "session held were let go. Input and changes are refused until they choose Resume Agent; reading the "
                + "screen, files and events still works. Wait for controlResumed with vm_events, then take a "
                + "screenshot before acting again.")
    }
}

// A job service whose every job has already ended with `result`.
private struct FinishedJobs: JobService {
    let id = JobID()
    let result: JobResult

    func status() -> JobStatus {
        JobStatus(
            id: id, kind: .run, summary: "Run true in a clone of alpine", machine: "alpine", state: .succeeded,
            result: result)
    }

    func startJob(_ request: JobRequest, media: HandedSource?) async throws -> JobStatus { status() }

    func job(_ id: JobID, waiting wait: Duration) async throws -> JobStatus { status() }

    func jobOutput(_ id: JobID, stream: GuestOutputStream, at offset: UInt64, length: Int, waiting wait: Duration)
        async throws -> GuestOutputChunk
    {
        GuestOutputChunk(data: Data(), offset: offset, isEnd: true)
    }

    func cancelJob(_ id: JobID) async throws {}

    func jobs() async throws -> [JobStatus] { [status()] }
}
