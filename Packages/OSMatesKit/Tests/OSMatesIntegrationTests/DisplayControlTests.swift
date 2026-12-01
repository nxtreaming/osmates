import AppKit
import CoreGraphics
import Foundation
import ImageIO
import OSMatesDomain
import Testing

// Screenshots of a machine's display and keyboard and pointer input into the guest, through the
// command-line tool. The test guest draws a known pattern and reports what reaches its input devices with evtest.
// Decision: ADR-0011.
extension IntegrationTests {
    @Suite struct DisplayControl {
        // An event as evtest prints it, such as "type 1 (EV_KEY), code 30 (KEY_A), value 1".
        struct InputEvent: Equatable, CustomStringConvertible {
            var code: String
            var value: Int

            var description: String { "\(code)=\(value)" }
        }

        static let display = DisplaySpec(width: 1024, height: 768)
        // The maximum of the guest pointer's ABS_X and ABS_Y axes.
        static let absoluteRange = 32767

        let environment = IntegrationEnvironment.current

        // A reader of each input device that reads every 40 ms, as one that falls behind does: at one key change a
        // millisecond 120 events come between two reads, past the 63 evdev keeps for it, and at the keyboard's pace
        // at most 18 (ADR-0066).
        func startMachine(named name: String, in environment: IntegrationEnvironment) async throws
            -> VirtualMachineSpec
        {
            let machine = try environment.makeMachine(
                named: name, display: Self.display, kernelOptions: "osmates.slowreader=40")
            try environment.start(machine)
            try await waitForInput(on: machine.spec, in: environment)
            return machine.spec
        }

        func waitForInput(on spec: VirtualMachineSpec, in environment: IntegrationEnvironment) async throws {
            _ = try #require(try await environment.waitForConsole(spec, containing: "OSMATES-TEST-GUEST display"))
            _ = try #require(
                try await environment.waitForConsole(spec, containing: "OSMATES-TEST-GUEST input-device event1"))
            // evtest prints a device's capabilities before it reports events.
            try await Task.sleep(for: .seconds(2))
        }

        // Runs `osmates vm <command> <machine> <arguments>` and returns the input events the guest reported for it.
        func events(
            from command: String,
            _ arguments: String...,
            on spec: VirtualMachineSpec,
            in environment: IntegrationEnvironment
        ) async throws -> [InputEvent] {
            let before = environment.console(of: spec).count
            try IntegrationEnvironment.run(environment.cli, ["vm", command, spec.name] + arguments)
            try await Task.sleep(for: .seconds(2))
            return events(since: before, on: spec, in: environment)
        }

        // The input events the guest reported after `before` bytes of its console. Events evdev dropped for evtest or
        // for the keyboard's slow reader are an issue.
        func events(since before: Int, on spec: VirtualMachineSpec, in environment: IntegrationEnvironment)
            -> [InputEvent]
        {
            let console = environment.console(of: spec)
            let keyboard = console.firstMatch(of: /OSMATES-TEST-GUEST input-device (\S+) [^\n]*Keyboard/)?.output.1
            if let keyboard {
                #expect(
                    console.contains("OSMATES-TEST-GUEST slow-reader \(keyboard) ready"), "the keyboard's slow reader")
            } else {
                Issue.record("The guest named no keyboard.")
            }
            let output = console.dropFirst(before)
            for line in output.split(separator: "\n") where line.contains("SYN_DROPPED") {
                if line.hasPrefix("Event: time") || keyboard.map({ line.contains("slow-reader \($0) ") }) == true {
                    Issue.record("evdev dropped events: \(line)")
                }
            }
            return output.split(separator: "\n").compactMap { line in
                guard line.hasPrefix("Event: time"), !line.contains("SYN_REPORT"), !line.contains("EV_MSC") else {
                    return nil
                }
                let fields = line.split(separator: " ")
                guard let codeIndex = fields.firstIndex(of: "code"), codeIndex + 2 < fields.count,
                    let value = fields.last.flatMap({ Int($0) })
                else { return nil }
                return InputEvent(
                    code: String(fields[codeIndex + 2].trimmingCharacters(in: ["(", ")", ","])), value: value)
            }
        }

        // A worker that became active without the person says which app was in use before it (ADR-0074).
        func stop(_ spec: VirtualMachineSpec, in environment: IntegrationEnvironment) {
            let log = (try? environment.run(environment.cli, "vm", "logs", spec.name, "--source", "worker")) ?? ""
            for line in log.split(separator: "\n") where line.contains("became active without the person") {
                print("\(spec.name)'s worker: \(line)")
            }
            environment.stop(spec)
        }

        // The guest pixel that an absolute pointer value lands on.
        func pixel(_ value: Int, across size: Int) -> Int {
            value * size / Self.absoluteRange
        }

        @Test(.timeLimit(.minutes(10))) func screenshotsShowTheGuestDisplayPixelForPixel() async throws {
            let environment = try #require(environment)
            let spec = try await startMachine(named: "s1-screenshot", in: environment)
            defer { stop(spec, in: environment) }
            let file = environment.workDirectory.appending(path: "s1-screenshot.png")

            try environment.run(environment.cli, "vm", "screenshot", spec.name, "--output", file.path)

            let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(image.width == Self.display.width && image.height == Self.display.height)
            #expect(try TestPattern.yellowSquare(in: image) == CGRect(x: 200, y: 100, width: 100, height: 100))
        }

        @Test(.timeLimit(.minutes(10))) func typedTextArrivesAsKeystrokesWithShift() async throws {
            let environment = try #require(environment)
            let spec = try await startMachine(named: "s1-keyboard", in: environment)
            defer { stop(spec, in: environment) }

            let typed = try await events(from: "type", "Ab1!", on: spec, in: environment)
            #expect(
                typed.filter { $0.value == 1 }.map(\.code)
                    == ["KEY_LEFTSHIFT", "KEY_A", "KEY_B", "KEY_1", "KEY_LEFTSHIFT", "KEY_1"])

            let combination = try await events(from: "key", "ctrl+c", "return", on: spec, in: environment)
            #expect(
                combination == [
                    .init(code: "KEY_LEFTCTRL", value: 1), .init(code: "KEY_C", value: 1),
                    .init(code: "KEY_C", value: 0), .init(code: "KEY_LEFTCTRL", value: 0),
                    .init(code: "KEY_ENTER", value: 1), .init(code: "KEY_ENTER", value: 0),
                ])

            // ADR-0048: the view's keyDown(with:) passes a Command shortcut to the guest, as the window's keys take it.
            let shortcut = try await events(from: "key", "cmd+q", on: spec, in: environment)
            #expect(
                shortcut == [
                    .init(code: "KEY_LEFTMETA", value: 1), .init(code: "KEY_Q", value: 1),
                    .init(code: "KEY_Q", value: 0), .init(code: "KEY_LEFTMETA", value: 0),
                ])
        }

        // ADR-0054: the framework's USB keyboard takes the ANSI codes of the keys' places, 50 for grave and 10 for the
        // ISO key next to left Shift. Help, the context menu key and the JIS keys reached no guest through it, so they
        // are refused, as keys no Mac keyboard has are, and a refused chord leaves its modifier up.
        @Test(.timeLimit(.minutes(10))) func isoKeysReachALinuxGuestAndTheOthersAreRefused() async throws {
            let environment = try #require(environment)
            let spec = try await startMachine(named: "s1-iso", in: environment)
            defer { stop(spec, in: environment) }

            let iso = try await events(from: "key", "grave", "intl-backslash", on: spec, in: environment)
            #expect(
                iso == [
                    .init(code: "KEY_GRAVE", value: 1), .init(code: "KEY_GRAVE", value: 0),
                    .init(code: "KEY_102ND", value: 1), .init(code: "KEY_102ND", value: 0),
                ])
            let mark = environment.console(of: spec).count
            let refused = [
                "intl-yen", "intl-ro", "keypad-comma", "lang1", "lang2", "kana-mode", "insert", "menu", "shift+insert",
            ]
            for keys in refused {
                do {
                    try IntegrationEnvironment.run(environment.cli, ["vm", "key", spec.name, keys])
                    Issue.record("\(keys) was not refused")
                } catch let failure as CommandFailure {
                    let key = keys.split(separator: "+").last.map(String.init) ?? keys
                    #expect(failure.output.contains("This machine's keyboard has no \(key) key."), "\(failure)")
                }
            }
            try IntegrationEnvironment.run(environment.cli, ["vm", "key", spec.name, "a"])
            try await Task.sleep(for: .seconds(2))
            #expect(
                events(since: mark, on: spec, in: environment) == [
                    .init(code: "KEY_A", value: 1), .init(code: "KEY_A", value: 0),
                ])
        }

        // A long line sent in one action arrives whole and in order, each key down and up, Shift held across a run.
        // Sent as one burst, most of it was lost; one keystroke a millisecond overflowed evtest's buffer.
        @Test(.timeLimit(.minutes(10))) func longTextArrivesWholeAndInOrder() async throws {
            let environment = try #require(environment)
            let spec = try await startMachine(named: "s1-long-text", in: environment)
            defer { stop(spec, in: environment) }
            let text = String(repeating: Self.sentence, count: 10)

            let before = environment.console(of: spec).count
            let started = ContinuousClock.now
            try environment.run(environment.cli, "vm", "type", spec.name, text)
            print("\(text.count) characters typed in \(ContinuousClock.now - started).")
            try await Task.sleep(for: .seconds(2))
            let typed = events(since: before, on: spec, in: environment)

            #expect(typed.filter { $0.code.hasPrefix("KEY_") && $0.value != 2 } == (try Self.keyEvents(typing: text)))
        }

        // Text that types for more than 30 seconds goes in parts within the bound, a request each, and every key down
        // and up arrives in order across them (ADR-0066).
        @Test(.timeLimit(.minutes(10))) func keysSendLongerTextInParts() async throws {
            let environment = try #require(environment)
            let spec = try await startMachine(named: "s1-parts", in: environment)
            defer { stop(spec, in: environment) }
            let text = String(repeating: Self.sentence, count: 15)
            let parts = InputAction.typingParts(of: text)
            #expect(parts.count == 2)

            let before = environment.console(of: spec).count
            let started = ContinuousClock.now
            try environment.run(environment.cli, "vm", "type", spec.name, text, "--method", "keys")
            print("\(text.count) characters typed in \(parts.count) parts in \(ContinuousClock.now - started).")
            try await Task.sleep(for: .seconds(2))
            let typed = events(since: before, on: spec, in: environment)

            let expected = try parts.flatMap(Self.keyEvents(typing:))
            #expect(typed.filter { $0.code.hasPrefix("KEY_") && $0.value != 2 } == expected)
        }

        static let sentence =
            "The quick brown fox jumps over the lazy dog, 0123456789 times! THE QUICK BROWN FOX jumps again."

        // evtest's key events for the sentence's keys, Shift held across a run.
        static func keyEvents(typing text: String) throws -> [InputEvent] {
            let names: [Key: String] = [
                .space: "KEY_SPACE", .comma: "KEY_COMMA", .period: "KEY_DOT", .shift: "KEY_LEFTSHIFT",
            ]
            func event(_ key: Key, _ value: Int) -> InputEvent {
                InputEvent(code: names[key] ?? "KEY_" + key.rawValue.uppercased(), value: value)
            }
            return try USKeyboardLayout.runs(typing: text).flatMap { run in
                let modifiers = run.modifiers
                return modifiers.map { event($0, 1) } + run.keys.flatMap { [event($0, 1), event($0, 0)] }
                    + modifiers.reversed().map { event($0, 0) }
            }
        }

        @Test(.timeLimit(.minutes(10))) func pointerActionsLandOnTheGuestPixel() async throws {
            let environment = try #require(environment)
            let spec = try await startMachine(named: "s1-pointer", in: environment)
            defer { stop(spec, in: environment) }

            let click = try await events(from: "click", "250", "150", "--button", "right", on: spec, in: environment)
            let x = try #require(click.last { $0.code == "ABS_X" }?.value)
            let y = try #require(click.last { $0.code == "ABS_Y" }?.value)
            #expect(pixel(x, across: Self.display.width) == 250 && pixel(y, across: Self.display.height) == 150)
            #expect(
                click.filter { $0.code.hasPrefix("BTN_") } == [
                    .init(code: "BTN_RIGHT", value: 1), .init(code: "BTN_RIGHT", value: 0),
                ])

            let drag = try await events(from: "drag", "10", "10", "600", "400", on: spec, in: environment)
            #expect(drag.first { $0.code == "BTN_LEFT" } == .init(code: "BTN_LEFT", value: 1))
            #expect(drag.last == .init(code: "BTN_LEFT", value: 0))
            let endX = try #require(drag.last { $0.code == "ABS_X" }?.value)
            let endY = try #require(drag.last { $0.code == "ABS_Y" }?.value)
            #expect(pixel(endX, across: Self.display.width) == 600 && pixel(endY, across: Self.display.height) == 400)
            #expect(
                drag.filter { $0.code == "ABS_X" }.count > 2, "The guest did not see the pointer move during the drag")

            let scroll = try await events(
                from: "scroll", "250", "150", "--dy", "2", "--dx", "-1", on: spec, in: environment)
            #expect(scroll.filter { $0.code == "REL_WHEEL" }.map(\.value).reduce(0, +) == -2)
            #expect(scroll.filter { $0.code == "REL_HWHEEL" }.map(\.value).reduce(0, +) == -1)
            // A scroll lands at its point wherever the Mac's pointer is.
            let scrollX = try #require(scroll.last { $0.code == "ABS_X" }?.value)
            let scrollY = try #require(scroll.last { $0.code == "ABS_Y" }?.value)
            #expect(
                pixel(scrollX, across: Self.display.width) == 250 && pixel(scrollY, across: Self.display.height) == 150,
                "\(scroll)")
        }

        @Test(.timeLimit(.minutes(10))) func pointerActionsHoldModifiersAndScrollByPartOfANotch() async throws {
            let environment = try #require(environment)
            let spec = try await startMachine(named: "m1-pointer", in: environment)
            defer { stop(spec, in: environment) }

            let click = try await events(from: "click", "250", "150", "--holding", "shift", on: spec, in: environment)
            #expect(
                click.filter { $0.code.hasPrefix("BTN_") || $0.code.hasPrefix("KEY_") } == [
                    .init(code: "KEY_LEFTSHIFT", value: 1), .init(code: "BTN_LEFT", value: 1),
                    .init(code: "BTN_LEFT", value: 0), .init(code: "KEY_LEFTSHIFT", value: 0),
                ])

            // The framework's pointing device has three buttons, and would send these as the middle one.
            for button in ["back", "forward"] {
                let refusal = #expect(throws: CommandFailure.self) {
                    try environment.run(environment.cli, "vm", "click", spec.name, "250", "150", "--button", button)
                }
                #expect(refusal?.output.contains("no \(button) button") == true, "\(String(describing: refusal))")
            }

            let half = try await events(from: "scroll", "250", "150", "--dy", "0.5", on: spec, in: environment)
            #expect(half.filter { $0.code == "REL_WHEEL_HI_RES" }.map(\.value).reduce(0, +) == -60)

            // The most notches a scroll takes, 12000 lines; the Mac trackpad's framework trapped on that.
            let most = try await events(from: "scroll", "250", "150", "--dy", "1000", on: spec, in: environment)
            #expect(most.filter { $0.code == "REL_WHEEL" }.map(\.value).reduce(0, +) == -1000, "\(most.suffix(8))")
        }

        // ADR-0048: input and screenshots follow the size the display shows; its window owns its scale.
        @Test(.timeLimit(.minutes(10))) func resizesTheDisplayAndInputFollowsTheShownSize() async throws {
            let environment = try #require(environment)
            let spec = try await startMachine(named: "display-resize", in: environment)
            defer { stop(spec, in: environment) }

            let refusal = environment.failure(["vm", "resize", spec.name, "1280x800", "--scale", "2"])
            #expect(
                refusal?.contains(DisplayError.scaleUnavailable(2).description) == true,
                "\(String(describing: refusal))")
            let failure = environment.failure(["vm", "resize", spec.name, "1280x800"])
            #expect(failure == nil, "\(String(describing: failure))")
            let shown = DisplaySpec(width: 1280, height: 800)

            let screenshot = environment.workDirectory.appending(path: "display-resize.png")
            try environment.run(environment.cli, "vm", "screenshot", spec.name, "--output", screenshot.path)
            let image = try TestPattern.image(fromPNG: Data(contentsOf: screenshot))
            #expect(image.width == shown.width && image.height == shown.height)
            // The console keeps its 1024 x 768 mode between bars: the pointer lands on its pixel, or its edge.
            let centre = try await events(
                from: "move", String(shown.width / 2), String(shown.height / 2), on: spec, in: environment)
            let x = try #require(centre.last { $0.code == "ABS_X" }?.value)
            let y = try #require(centre.last { $0.code == "ABS_Y" }?.value)
            #expect(abs(pixel(x, across: Self.display.width) - Self.display.width / 2) <= 1, "\(centre)")
            #expect(abs(pixel(y, across: Self.display.height) - Self.display.height / 2) <= 1, "\(centre)")
            let bar = try await events(
                from: "move", String(shown.width - 1), String(shown.height / 2), on: spec, in: environment)
            #expect(bar.last { $0.code == "ABS_X" }?.value == Self.absoluteRange, "\(bar)")
            let outside = #expect(throws: CommandFailure.self) {
                try environment.run(environment.cli, "vm", "move", spec.name, String(shown.width), "10")
            }
            #expect(outside?.output.contains("outside the \(shown.width) x \(shown.height) display") == true)
        }

        // ADR-0048: the person's pause holds the guest; input is refused with the reason until it resumes.
        @Test(.timeLimit(.minutes(10))) func pausesAndResumes() async throws {
            let environment = try #require(environment)
            let spec = try await startMachine(named: "display-pause", in: environment)
            defer { stop(spec, in: environment) }
            // The Mac's frames can trail what the guest drew; the pattern is whole once none comes.
            try environment.run(
                environment.cli, "vm", "wait", spec.name, "--until", "stable", "--quiet", "1000", "--timeout", "20")

            try environment.run(environment.cli, "vm", "pause", spec.name)

            let status = try #require(try environment.status(of: spec))
            #expect(status.state == .paused && status.detail == PauseReason.person.description)
            let refused = environment.failure(["vm", "key", spec.name, "a"])
            #expect(refused?.contains("paused") == true, "\(String(describing: refused))")
            #expect(environment.failure(["vm", "pause", spec.name]) == nil, "a second pause changes nothing")
            // The window's paused overlay is a child window, which screenshots leave out.
            let file = environment.workDirectory.appending(path: "display-pause.png")
            try environment.run(environment.cli, "vm", "screenshot", spec.name, "--output", file.path)
            let png = try Data(contentsOf: file)
            let square = try TestPattern.yellowSquare(in: try TestPattern.image(fromPNG: png))
            if square != CGRect(x: 200, y: 100, width: 100, height: 100) {
                Attachment.record(png, named: "\(spec.name)-paused.png")
            }
            #expect(square == CGRect(x: 200, y: 100, width: 100, height: 100), "\(String(describing: square))")
            try environment.run(environment.cli, "vm", "resume", spec.name)
            #expect(try environment.status(of: spec)?.state == .running)
            let typed = try await events(from: "key", "a", on: spec, in: environment)
            #expect(typed.contains(InputEvent(code: "KEY_A", value: 1)), "\(typed)")
            let again = environment.failure(["vm", "resume", spec.name])
            #expect(again?.contains("is not paused") == true, "\(String(describing: again))")
        }

        // Times in ms after the line was sent, from the audit trail.
        struct Kill: CustomStringConvertible {
            var delay: Int
            var call: Int?
            var perform: Int?
            var outcome: String?
            var wentDown: Bool
            var wentUp: Bool

            var description: String {
                "killed at \(delay) ms: call \(call.map { "\($0) ms" } ?? "none"), perform "
                    + "\(perform.map { "\($0) ms" } ?? "none") (\(outcome ?? "no result")), key "
                    + (wentDown ? (wentUp ? "down and up" : "down, still down") : "never down")
            }
        }

        // A session's end stops its input in flight and lets go what it holds (ADR-0074 point 13).
        @Test(.timeLimit(.minutes(10))) func aCallersKeysAndButtonsGoUpWhenItsSessionEnds() async throws {
            let environment = try #require(environment)
            let spec = try await startMachine(named: "display-callers", in: environment)
            defer { stop(spec, in: environment) }
            func seen(_ code: String, _ value: Int, since mark: Int) -> Bool {
                events(since: mark, on: spec, in: environment).contains(InputEvent(code: code, value: value))
            }
            func within(_ limit: Duration, _ condition: () -> Bool) async throws -> Bool {
                let deadline = ContinuousClock.now + limit
                while !condition(), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(100))
                }
                return condition()
            }
            func act(_ session: MCPSession, _ action: [String: Any]) throws {
                let result = try session.call("input_actions", ["vm": spec.name, "actions": [action]])
                #expect(result["isError"] as? Bool != true, "\(result)")
            }
            func session() async throws -> MCPSession {
                let free = try await environment.eventually(timeout: .seconds(10)) {
                    (try? environment.run(environment.cli, "vm", "control", spec.name))?.contains("No agent") == true
                }
                #expect(free, "the session before still drives \(spec.name)")
                return try MCPSession(environment: environment, machine: spec.name)
            }
            // Killed 0 to 50 ms after the send, the device set first by the person's input, which takes no lease.
            func killed(from what: String, _ setDevice: () throws -> Void) async throws -> [Kill] {
                var kills: [Kill] = []
                for delay in [0, 5, 10, 20, 50] {
                    let early = try await session()
                    _ = try early.call("vm_info", ["vm": spec.name])
                    try setDevice()
                    let mark = environment.console(of: spec).count
                    let started = Date.now
                    try early.send(
                        "input_actions", ["vm": spec.name, "actions": [["action": "key_down", "key": "ctrl"]]])
                    let sent = Date.now
                    try await Task.sleep(for: .milliseconds(delay))
                    early.kill()
                    try await Task.sleep(for: .seconds(3))
                    // A result record names no session or tool, only the call it answers.
                    let all = try environment.auditRecords(since: started)
                    let records = all.filter {
                        $0.by?.session?.hasPrefix("\(early.processIdentifier)@") == true
                            && $0.tool?.name == "input_actions"
                    }
                    let perform = records.first { $0.type == .call && $0.op == "perform" }
                    let result = perform.flatMap { call in all.first { $0.type == .result && $0.ref == call.seq } }
                    func after(_ record: AuditRecord?) -> Int? {
                        record?.date.map { Int(($0.timeIntervalSince(sent) * 1000).rounded()) }
                    }
                    let kill = Kill(
                        delay: delay, call: after(records.first { $0.type == .call }), perform: after(perform),
                        outcome: result?.outcome.map {
                            [$0.result.rawValue, $0.error].compactMap { $0 }.joined(separator: " ")
                        },
                        wentDown: seen("KEY_LEFTCTRL", 1, since: mark), wentUp: seen("KEY_LEFTCTRL", 0, since: mark))
                    print("From the \(what), \(kill).")
                    kills.append(kill)
                }
                return kills
            }

            let holding = try await session()
            var mark = environment.console(of: spec).count
            try holding.send(
                "input_actions", ["vm": spec.name, "actions": [["action": "hold_key", "text": "alt", "duration": 30]]])
            #expect(try await within(.seconds(10)) { seen("KEY_LEFTALT", 1, since: mark) })
            mark = environment.console(of: spec).count
            holding.kill()
            #expect(try await within(.seconds(2)) { seen("KEY_LEFTALT", 0, since: mark) }, "hold_key's alt went up")

            let button = try await session()
            try act(button, ["action": "left_mouse_down", "coordinate": [300, 200]])
            mark = environment.console(of: spec).count
            button.kill()
            #expect(try await within(.seconds(2)) { seen("BTN_LEFT", 0, since: mark) }, "the left button went up")

            let keyboard = try await killed(from: "keyboard") {
                try environment.run(environment.cli, "vm", "key", spec.name, "shift")
            }
            let pointer = try await killed(from: "pointer") {
                try environment.run(environment.cli, "vm", "move", spec.name, "300", "200")
            }
            for kill in keyboard + pointer where kill.wentDown {
                #expect(kill.wentUp, "\(kill)")
            }
            #expect(keyboard.contains { $0.wentDown }, "no killed key_down reached the guest from the keyboard")
            for (what, kills) in [("keyboard", keyboard), ("pointer", pointer)] {
                #expect(
                    kills.first { $0.delay == 20 }?.perform != nil,
                    "osmatesd did not have the 20 ms kill's perform from the \(what)")
            }

            let shift = try await session()
            mark = environment.console(of: spec).count
            try act(shift, ["action": "key_down", "key": "shift"])
            #expect(try await within(.seconds(5)) { seen("KEY_LEFTSHIFT", 1, since: mark) })
            mark = environment.console(of: spec).count
            shift.close()
            #expect(try await within(.seconds(2)) { seen("KEY_LEFTSHIFT", 0, since: mark) }, "its session closed")
        }

        // ADR-0074: a machine started from the CLI shows its window and leaves the app in use frontmost.
        @Test(.timeLimit(.minutes(10))) func aCLIStartLeavesTheAppInUseFrontmost() async throws {
            let environment = try #require(environment)
            let spec = try await startMachine(named: "display-cli-start", in: environment)
            defer { stop(spec, in: environment) }
            let worker = try #require(try environment.status(of: spec)?.workerProcessIdentifier)
            func windowsOnScreen() -> Int {
                let windows =
                    CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                    as? [[String: Any]] ?? []
                return windows.filter { ($0[kCGWindowOwnerPID as String] as? pid_t) == worker }.count
            }

            #expect(try await environment.eventually(timeout: .seconds(10)) { windowsOnScreen() > 0 }, "its window")
            // A new instance: a running application's properties change only while the main run loop runs.
            let application = try #require(NSRunningApplication(processIdentifier: worker))
            #expect(!application.isActive, "the worker took the foreground")
        }

        @Test(.timeLimit(.minutes(10))) func inputMovesTheFrameCount() async throws {
            let environment = try #require(environment)
            let spec = try await startMachine(named: "m1-frames", in: environment)
            defer { stop(spec, in: environment) }
            func frame() throws -> FrameID {
                let output = try environment.run(
                    environment.cli, "vm", "wait", spec.name, "--until", "stable", "--quiet", "300")
                return try Self.frame(in: output)
            }

            let before = try frame()
            try environment.run(environment.cli, "vm", "key", spec.name, "shift")
            let started = ContinuousClock.now
            let changed = try environment.run(
                environment.cli, "vm", "wait", spec.name, "--since", before.description, "--timeout", "5")
            #expect(ContinuousClock.now - started < .seconds(2))
            #expect(try Self.frame(in: changed).changed(since: before))
        }

        // The frame id `vm screenshot` and `vm wait` print.
        static func frame(in output: String) throws -> FrameID {
            try #require(
                output.firstMatch(of: /[Ff]rame ([0-9a-f]{8}-[0-9]+)/).flatMap { FrameID(String($0.output.1)) },
                "\(output)")
        }

        // Pointer input that names a frame is refused once the display has shown another size, or the machine
        // started again, since that frame, with nothing reaching the guest; a frame of the display as it is lands at
        // its pixel. A screenshot right after a resize is of the new size (ADR-0108).
        @Test(.timeLimit(.minutes(10))) func refusesInputFromBeforeAResizeOrARestart() async throws {
            let environment = try #require(environment)
            let machine = try environment.makeMachine(
                named: "display-frames", display: Self.display, kernelOptions: "osmates.slowreader=40")
            try environment.start(machine)
            let spec = machine.spec
            defer { stop(spec, in: environment) }
            try await waitForInput(on: spec, in: environment)
            func screenshot(_ name: String) throws -> (frame: FrameID, image: CGImage) {
                let file = environment.workDirectory.appending(path: "display-frames-\(name).png")
                let output = try environment.run(environment.cli, "vm", "screenshot", spec.name, "--output", file.path)
                return (try Self.frame(in: output), try TestPattern.image(fromPNG: Data(contentsOf: file)))
            }
            func refused(_ frame: FrameID, shows size: String) async throws {
                let mark = environment.console(of: spec).count
                let refusal = #expect(throws: CommandFailure.self) {
                    try environment.run(environment.cli, "vm", "click", spec.name, "250", "150", "--frame", "\(frame)")
                }
                #expect(refusal?.status == 65, "\(String(describing: refusal))")
                #expect(refusal?.output.contains("It shows \(size) now.") == true, "\(String(describing: refusal))")
                #expect(refusal?.output.contains("osmates vm screenshot \(spec.name)") == true)
                try await Task.sleep(for: .seconds(2))
                #expect(events(since: mark, on: spec, in: environment).isEmpty, "the refused click reached the guest")
            }
            func lands(_ events: [InputEvent], at point: (x: Int, y: Int)) throws {
                let x = try #require(events.last { $0.code == "ABS_X" }?.value)
                let y = try #require(events.last { $0.code == "ABS_Y" }?.value)
                #expect(abs(pixel(x, across: Self.display.width) - point.x) <= 1, "\(events)")
                #expect(abs(pixel(y, across: Self.display.height) - point.y) <= 1, "\(events)")
            }

            let a = try screenshot("a").frame
            try lands(
                try await events(from: "click", "250", "150", "--frame", "\(a)", on: spec, in: environment),
                at: (250, 150))

            // The wait keeps the stream running, so the resize reconfigures it.
            try environment.run(environment.cli, "vm", "wait", spec.name, "--until", "stable", "--quiet", "300")
            try environment.run(environment.cli, "vm", "resize", spec.name, "1281x801")
            let odd = try screenshot("odd")
            #expect(odd.image.width == 1281 && odd.image.height == 801)
            #expect(odd.frame.epoch != a.epoch)
            try environment.run(environment.cli, "vm", "resize", spec.name, "1280x800")
            try await refused(a, shows: "1280 x 800")

            let session = try MCPSession(environment: environment, machine: spec.name)
            defer { session.close() }
            let mark = environment.console(of: spec).count
            let result = try session.call(
                "input_actions",
                [
                    "vm": spec.name, "frame_id": "\(a)",
                    "actions": [["action": "left_click", "coordinate": [250, 150]]],
                ])
            let error = (result["structuredContent"] as? [String: Any])?["error"] as? [String: Any]
            #expect(result["isError"] as? Bool == true && error?["code"] as? String == "frameOutdated", "\(result)")
            #expect(error?["kind"] as? String == "wrongInput")
            try await Task.sleep(for: .seconds(2))
            #expect(events(since: mark, on: spec, in: environment).isEmpty, "the refused click reached the guest")
            let asked = ContinuousClock.now
            let waited = try session.call(
                "screen_wait", ["vm": spec.name, "since_frame": "\(a)", "screenshot": false, "timeout_seconds": 10])
            #expect(ContinuousClock.now - asked < .seconds(1), "a frame of another epoch is a change")
            #expect((waited["structuredContent"] as? [String: Any])?["satisfied"] as? Bool == true, "\(waited)")

            // The console keeps its 1024 x 768 mode between bars: the new frame's centre is its centre.
            let b = try screenshot("b").frame
            try lands(
                try await events(from: "move", "640", "400", "--frame", "\(b)", on: spec, in: environment),
                at: (Self.display.width / 2, Self.display.height / 2))

            // At the machine's own size again, a stop and a start refuse the last frame of the run before.
            try environment.run(environment.cli, "vm", "resize", spec.name, "1024x768")
            let c = try screenshot("c").frame
            let console = environment.console(of: spec).count
            environment.stop(spec)
            try environment.start(machine)
            let emptied = try await environment.eventually(timeout: .seconds(30)) {
                environment.console(of: spec).count < console
            }
            #expect(emptied, "the worker of the second start emptied the console log")
            try await waitForInput(on: spec, in: environment)
            try await refused(c, shows: "1024 x 768")
            let d = try screenshot("d").frame
            #expect(d.epoch != c.epoch)
            try lands(
                try await events(from: "click", "250", "150", "--frame", "\(d)", on: spec, in: environment),
                at: (250, 150))
        }
    }
}
