import AppKit
import OSMatesDomain
import Synchronization
import XCTest

// The worker's debug lines of the agent's pointer and of its input, each with when it was logged, from
// `log stream`, which reads the debug messages of the person's own processes (ADR-0085).
final class WorkerLog {
    private final class Lines: Sendable {
        let all = Mutex<[(message: String, at: Date)]>([])
    }

    private let process = Process()
    private let output = Pipe()
    private let lines = Lines()

    init() throws {
        process.executableURL = URL(filePath: "/usr/bin/log")
        process.arguments = [
            "stream", "--level", "debug", "--style", "ndjson", "--predicate",
            "subsystem == \"com.osmates.OSMates\" AND (category == \"agent-pointer\" OR category == \"input\")",
        ]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let reading = output.fileHandleForReading
        let lines = lines
        Thread {
            var buffer = Data()
            let format = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
            while true {
                let chunk = reading.availableData
                guard !chunk.isEmpty else { return }
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = Data(buffer[..<newline])
                    buffer.removeSubrange(...newline)
                    guard let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                        let message = entry["eventMessage"] as? String,
                        let stamp = entry["timestamp"] as? String
                    else { continue }
                    // "2026-10-26 12:00:00.123456+0700"
                    let iso = stamp.replacingOccurrences(of: " ", with: "T").replacing(
                        #/(\.\d{3})\d*/#, with: { $0.output.1 })
                    let at = (try? format.parse(iso)) ?? .now
                    lines.all.withLock { $0.append((message, at)) }
                }
            }
        }.start()
        // `log stream` starts streaming a moment after it starts.
        Thread.sleep(forTimeInterval: 1)
    }

    func time(of message: String, within timeout: TimeInterval = 10) -> Date? {
        var found: Date?
        _ = UITestSupport.waitUntil(timeout: timeout) {
            found = lines.all.withLock { $0.last { $0.message == message }?.at }
            return found != nil
        }
        return found
    }

    func end() {
        process.terminate()
        process.waitUntilExit()
    }
}

// What the UI tests of an agent's machine share: its `osmates mcp` session, the worker's log, and the agent's screen.
extension MachineWindowUITestCase {
    func agentScreenshot(_ agent: MCPSession) throws -> (image: NSBitmapImageRep, frame: String) {
        let reply = try agent.answer(
            "screen_capture", ["vm": spec.id.description, "format": "png", "max_long_edge": 1280])
        let content = (reply.result["content"] as? [[String: Any]]) ?? []
        guard let encoded = content.first(where: { $0["type"] as? String == "image" })?["data"] as? String,
            let data = Data(base64Encoded: encoded), let image = NSBitmapImageRep(data: data)
        else { throw UITestSupport.CommandFailure(command: "screen_capture", reason: "returned no image") }
        let frame = reply.text.firstMatch(of: /frame_id ([0-9a-f]{8}-\d+)/).map { String($0.output.1) } ?? "none"
        return (image, frame)
    }

    // The screen point of a guest pixel's centre: the display element spans the guest's whole display.
    func screenPoint(ofPixel point: DisplayPoint, width: Int, height: Int) -> CGPoint {
        let frame = display.frame
        return CGPoint(
            x: frame.minX + (Double(point.x) + 0.5) / Double(width) * frame.width,
            y: frame.minY + (Double(point.y) + 0.5) / Double(height) * frame.height)
    }

    // The pixels of a width x height grid over the display, the guest's or a screenshot's, that a screen rectangle
    // covers, clamped to it.
    func guestPixels(of rect: CGRect, width: Int, height: Int) -> (x: ClosedRange<Int>, y: ClosedRange<Int>) {
        let frame = display.frame
        func pixel(_ value: Double, _ origin: Double, _ length: Double, _ count: Int) -> Int {
            min(max(Int(((value - origin) / length * Double(count)).rounded(.down)), 0), count - 1)
        }
        let left = pixel(rect.minX, frame.minX, frame.width, width)
        let right = pixel(rect.maxX, frame.minX, frame.width, width)
        let top = pixel(rect.minY, frame.minY, frame.height, height)
        let bottom = pixel(rect.maxY, frame.minY, frame.height, height)
        return (left...max(left, right), top...max(top, bottom))
    }

    static func channels(_ image: NSBitmapImageRep, _ x: Int, _ y: Int) -> [Int] {
        guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return [] }
        return [color.redComponent, color.greenComponent, color.blueComponent].map { Int(($0 * 255).rounded()) }
    }

    static func near(_ first: [Int], _ second: [Int], within tolerance: Int) -> Bool {
        first.count == second.count && zip(first, second).allSatisfy { abs($0 - $1) <= tolerance }
    }

    var agentPointer: XCUIElement {
        worker.descendants(matching: .any)["agent.pointer"]
    }

    var agentTarget: XCUIElement {
        worker.descendants(matching: .any)["agent.target"]
    }

    // Under the toolbar while the agent has the lease, in system text with default-size buttons (ADR-0077 point 12).
    var controlAccessory: XCUIElement {
        window.descendants(matching: .any)["control.accessory"]
    }

    func click(_ x: Int, _ y: Int, by agent: MCPSession) throws -> MCPSession.Reply {
        try agent.answer(
            "input_actions",
            ["vm": spec.id.description, "actions": [["action": "left_click", "coordinate": [x, y]]]])
    }

    // Finder in front, as the person works in another app; the click on the display is their first in the window.
    func bringFinderForward() {
        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        finder.activate()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { finder.state == .runningForeground })
    }
}

// The Linux test guest on Virtualization.framework, whose evtest reports what reaches its devices, driven by a real
// `osmates mcp` session. The tests never touch the display before the agent's first call: a lease that starts within
// 30 seconds of the person's input starts paused.
final class VirtualizationAgentControlUITests: TestGuestWindowUITestCase {
    var agent: MCPSession!
    var log: WorkerLog!

    override func setUp() async throws {
        try await super.setUp()
        agent = try UITestSupport.mcpSession(on: spec.id.description)
        log = try WorkerLog()
    }

    override func tearDown() async throws {
        agent?.end()
        log?.end()
        try await super.tearDown()
    }

    func testDrawsTheAgentsPointerAtTheTargetBeforeItsClick() throws {
        XCTAssertFalse(try click(100, 100, by: agent).isError)
        let mark = console.count

        XCTAssertFalse(try click(900, 700, by: agent).isError)

        let arrived = try XCTUnwrap(log.time(of: "arrived 900,700"))
        let released = try XCTUnwrap(log.time(of: "released 900,700"))
        let down = try XCTUnwrap(log.time(of: "button down 900,700"))
        XCTAssertGreaterThanOrEqual(released.timeIntervalSince(arrived), 0.12)
        XCTAssertLessThanOrEqual(released, down)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.events(since: mark).contains("BTN_LEFT 0") })
        XCTAssertTrue(events(since: mark).contains("BTN_LEFT 1"))
        let tip = screenPoint(ofPixel: DisplayPoint(x: 900, y: 700), width: 1024, height: 768)
        XCTAssertTrue(agentPointer.waitForExistence(timeout: 5))
        XCTAssertEqual(agentPointer.frame.minX, tip.x, accuracy: 2)
        XCTAssertEqual(agentPointer.frame.minY, tip.y, accuracy: 2)
        XCTAssertTrue(agentPointer.label.hasPrefix("Pointer of “"), agentPointer.label)
        XCTAssertTrue(controlAccessory.label.hasSuffix(" is using this machine."), controlAccessory.label)
        XCTAssertTrue(window.descendants(matching: .any)["control.take"].isHittable)
    }

    // A single click from another app stops the agent's typing within a second; its keys go up, nothing of the click
    // reaches the guest, and the agent's next call gets the pause error until Resume Agent.
    func testAClickFromAnotherAppTakesControlWithinASecond() throws {
        XCTAssertFalse(try click(600, 500, by: agent).isError)
        bringFinderForward()
        let mark = console.count
        let typing = try agent.start(
            "type_text",
            ["vm": spec.id.description, "text": String(repeating: "a", count: 1000), "method": "keys"])
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 20) { self.events(since: mark).filter { $0 == "KEY_A 1" }.count >= 10 })

        display.click()

        let tookControl = try XCTUnwrap(log.time(of: "took control"))
        let reply = try agent.reply(to: typing, of: "type_text")
        XCTAssertTrue(reply.isError)
        XCTAssertTrue(reply.text.contains("The person took control of"), reply.text)
        XCTAssertLessThan(reply.arrived.timeIntervalSince(tookControl), 1)
        let afterOne = events(since: mark).filter { $0 == "KEY_A 1" }.count
        Thread.sleep(forTimeInterval: 2)
        let events = events(since: mark)
        XCTAssertEqual(events.filter { $0 == "KEY_A 1" }.count, afterOne)
        XCTAssertEqual(events.filter { $0 == "KEY_A 1" }.count, events.filter { $0 == "KEY_A 0" }.count)
        XCTAssertFalse(events.contains("BTN_LEFT 1"), "the takeover click reaches nothing")
        XCTAssertEqual(UITestSupport.frontmostProcess(), status?.workerProcessIdentifier)
        let refused = try click(600, 500, by: agent)
        XCTAssertTrue(refused.isError && refused.text.contains("Resume Agent"), refused.text)
        XCTAssertTrue(controlAccessory.label.hasPrefix("You have control."), controlAccessory.label)
        for button in ["control.resume", "control.end"] {
            XCTAssertTrue(window.descendants(matching: .any)[button].isHittable, button)
        }

        let mine = console.count
        display.click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.events(since: mine).contains("BTN_LEFT 0") })
        display.typeKey("b", modifierFlags: [])
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.events(since: mine).contains("KEY_B 0") })

        window.descendants(matching: .any)["control.resume"].click()
        let resumed = console.count
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? self.click(600, 500, by: self.agent))?.isError == false })
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.events(since: resumed).contains("BTN_LEFT 1") })
    }

    func testAKeyTakesControlWhileCaptured() throws {
        worker.activate()
        chooseIOMenu("Capture Keyboard")
        Thread.sleep(forTimeInterval: MachineLease.recentInput + 1)
        XCTAssertFalse(try click(600, 500, by: agent).isError)
        let mark = console.count
        let typing = try agent.start(
            "type_text",
            ["vm": spec.id.description, "text": String(repeating: "a", count: 1000), "method": "keys"])
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 20) { self.events(since: mark).filter { $0 == "KEY_A 1" }.count >= 10 })

        display.typeKey("b", modifierFlags: [])

        XCTAssertTrue(try agent.reply(to: typing, of: "type_text").isError)
        XCTAssertFalse(events(since: mark).contains("KEY_B 1"), "the takeover key reaches nothing")
        let mine = console.count
        display.typeKey("c", modifierFlags: [])
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.events(since: mine).contains("KEY_C 0") })
    }

    func testHoverDoesNotReachTheGuestWhileTheAgentDrives() throws {
        XCTAssertFalse(try click(600, 500, by: agent).isError)
        let mark = console.count

        for offset in [0.2, 0.5, 0.8] {
            display.coordinate(withNormalizedOffset: CGVector(dx: offset, dy: offset)).hover()
        }
        Thread.sleep(forTimeInterval: 2)

        XCTAssertFalse(events(since: mark).contains { $0.hasPrefix("ABS_") }, "\(events(since: mark))")
        XCTAssertTrue((try UITestSupport.osmates("vm", "info", spec.id.description)).contains("is driving"))
    }

    // Two of the agent's calls at once are never the person's: the lease stays the agent's (ADR-0085).
    func testParallelAgentCallsDoNotPauseTheAgent() throws {
        XCTAssertFalse(try click(600, 500, by: agent).isError)

        let first = try agent.start(
            "input_actions",
            ["vm": spec.id.description, "actions": [["action": "left_click", "coordinate": [100, 600]]]])
        let second = try agent.start(
            "type_text", ["vm": spec.id.description, "text": "parallel", "method": "keys"])

        XCTAssertFalse(try agent.reply(to: first, of: "input_actions").isError)
        XCTAssertFalse(try agent.reply(to: second, of: "type_text").isError)
        XCTAssertTrue((try UITestSupport.osmates("vm", "info", spec.id.description)).contains("is driving"))
    }

    // A modifier the person holds as they give control back never takes it again (ADR-0085).
    func testResumeWhileAModifierIsHeldLetsTheAgentGoOn() throws {
        XCTAssertFalse(try click(600, 500, by: agent).isError)
        display.click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 5) { (try? self.click(600, 500, by: self.agent))?.isError == true })

        XCUIElement.perform(withKeyModifiers: .shift) {
            self.window.descendants(matching: .any)["control.resume"].click()
            Thread.sleep(forTimeInterval: 1)
        }

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? self.click(600, 500, by: self.agent))?.isError == false })
        XCTAssertTrue((try UITestSupport.osmates("vm", "info", spec.id.description)).contains("is driving"))
    }

    // Inside the agent's pointer and target, the agent's screenshot shows the guest's background, (32, 48, 96).
    func testScreenshotsForTheAgentShowNoPointer() throws {
        XCTAssertFalse(try click(600, 500, by: agent).isError)
        XCTAssertTrue(agentPointer.waitForExistence(timeout: 5))
        let (image, _) = try agentScreenshot(agent)
        let background = Self.channels(image, 100, 600)
        XCTAssertEqual(background.count, 3)

        for element in [agentPointer, agentTarget] where element.exists {
            let pixels = guestPixels(of: element.frame, width: image.pixelsWide, height: image.pixelsHigh)
            for x in pixels.x {
                for y in pixels.y {
                    XCTAssertTrue(Self.near(Self.channels(image, x, y), background, within: 8), "pixel \(x), \(y)")
                }
            }
        }
        let arrow = agentPointer.frame
        let screen = XCUIScreen.main.screenshot().image
        let center = CGPoint(x: arrow.minX + 6, y: arrow.minY + 12)
        let seen = Self.color(of: screen, at: center)
        XCTAssertEqual(seen.count, 3)
        XCTAssertFalse(Self.near(seen, background, within: 40), "the person sees the pointer: \(seen)")
    }

    func testPointerMotionAddsNoFrame() throws {
        XCTAssertFalse(try click(600, 500, by: agent).isError)
        Thread.sleep(forTimeInterval: 0.5)
        let early = try agentScreenshot(agent).frame

        Thread.sleep(forTimeInterval: 2)

        XCTAssertEqual(try agentScreenshot(agent).frame, early, "the pointer's dim and the ring's pulse add none")
    }

    static func color(of image: NSImage, at point: CGPoint) -> [Int] {
        guard
            let representation = image.representations.first as? NSBitmapImageRep
                ?? image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))
        else {
            return []
        }
        let scale = Double(representation.pixelsWide) / image.size.width
        let screen = NSScreen.main?.frame ?? .zero
        return channels(representation, Int(point.x * scale), Int((point.y - screen.minY) * scale))
    }
}

// The engine's firmware shell, which echoes what it is typed, driven by a real `osmates mcp` session.
final class EngineAgentControlUITests: MachineWindowUITestCase {
    var agent: MCPSession!
    var log: WorkerLog!

    override func setUp() async throws {
        try await super.setUp()
        try await startFirmware()
        agent = try UITestSupport.mcpSession(on: spec.id.description)
        log = try WorkerLog()
    }

    override func tearDown() async throws {
        agent?.end()
        log?.end()
        try await super.tearDown()
    }

    func testDrawsTheAgentsPointerBeforeItsClick() throws {
        XCTAssertFalse(try click(100, 100, by: agent).isError)

        XCTAssertFalse(try click(1000, 650, by: agent).isError)

        let arrived = try XCTUnwrap(log.time(of: "arrived 1000,650"))
        let released = try XCTUnwrap(log.time(of: "released 1000,650"))
        let down = try XCTUnwrap(log.time(of: "button down 1000,650"))
        XCTAssertGreaterThanOrEqual(released.timeIntervalSince(arrived), 0.12)
        XCTAssertLessThanOrEqual(released, down)
        let tip = screenPoint(ofPixel: DisplayPoint(x: 1000, y: 650), width: 1280, height: 800)
        XCTAssertTrue(agentPointer.waitForExistence(timeout: 5))
        XCTAssertEqual(agentPointer.frame.minX, tip.x, accuracy: 2)
        XCTAssertEqual(agentPointer.frame.minY, tip.y, accuracy: 2)
        XCTAssertTrue(agentPointer.label.hasPrefix("Pointer of “"), agentPointer.label)
        XCTAssertTrue(controlAccessory.label.hasSuffix(" is using this machine."), controlAccessory.label)
        XCTAssertTrue(window.descendants(matching: .any)["control.take"].isHittable)
    }

    // The agent's capitals hold Shift across the run (ADR-0066): the person's and the agent's text after the takeover
    // come out in lowercase only once the takeover let Shift go.
    func testAClickFromAnotherAppTakesControlFromTypingWithinASecond() throws {
        XCTAssertFalse(try click(1000, 650, by: agent).isError)
        bringFinderForward()
        let typing = try agent.start(
            "type_text",
            ["vm": spec.id.description, "text": "echo control-" + String(repeating: "X", count: 990), "method": "keys"])
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 20) { self.console.filter { $0 == "X" }.count >= 10 })

        display.click()

        let tookControl = try XCTUnwrap(log.time(of: "took control"))
        let reply = try agent.reply(to: typing, of: "type_text")
        XCTAssertTrue(reply.isError && reply.text.contains("The person took control of"), reply.text)
        XCTAssertLessThan(reply.arrived.timeIntervalSince(tookControl), 1)
        let afterOne = console.filter { $0 == "X" }.count
        Thread.sleep(forTimeInterval: 2)
        XCTAssertEqual(console.filter { $0 == "X" }.count, afterOne)
        let refused = try agent.answer("type_text", ["vm": spec.id.description, "text": "more", "method": "keys"])
        XCTAssertTrue(refused.isError)

        display.click()
        display.typeText("\necho control-person\n")
        expectConsole("\ncontrol-person")
        window.descendants(matching: .any)["control.resume"].click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                (try? self.agent.answer(
                    "type_text", ["vm": self.spec.id.description, "text": "echo control-agent\n", "method": "keys"]))?
                    .isError == false
            })
        expectConsole("\ncontrol-agent")
    }

    func testHoverDoesNotMoveTheGuestPointer() throws {
        XCTAssertFalse(try click(1000, 650, by: agent).isError)

        for offset in [0.2, 0.5, 0.8] {
            display.coordinate(withNormalizedOffset: CGVector(dx: offset, dy: offset)).hover()
        }

        let position = try agent.answer(
            "input_actions", ["vm": spec.id.description, "actions": [["action": "cursor_position"]]])
        XCTAssertTrue(position.text.contains("X=1000, Y=650"), position.text)
    }

    // Two of the agent's calls at once are never the person's: the lease stays the agent's (ADR-0085).
    func testParallelAgentCallsDoNotPauseTheAgent() throws {
        XCTAssertFalse(try click(1000, 650, by: agent).isError)

        let first = try agent.start(
            "input_actions",
            ["vm": spec.id.description, "actions": [["action": "left_click", "coordinate": [200, 600]]]])
        let second = try agent.start(
            "type_text", ["vm": spec.id.description, "text": "echo control-parallel\n", "method": "keys"])

        XCTAssertFalse(try agent.reply(to: first, of: "input_actions").isError)
        XCTAssertFalse(try agent.reply(to: second, of: "type_text").isError)
        expectConsole("\ncontrol-parallel")
        XCTAssertTrue((try UITestSupport.osmates("vm", "info", spec.id.description)).contains("is driving"))
    }

    // A modifier the person holds as they give control back never takes it again, and the guest has none of theirs
    // down once the agent drives: the agent's text typed while Shift is still held comes out in lowercase.
    func testResumeWhileAModifierIsHeldLetsTheAgentGoOn() throws {
        XCTAssertFalse(try click(1000, 650, by: agent).isError)
        display.click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 5) { (try? self.click(1000, 650, by: self.agent))?.isError == true })

        XCUIElement.perform(withKeyModifiers: .shift) {
            self.window.descendants(matching: .any)["control.resume"].click()
            XCTAssertTrue(
                UITestSupport.waitUntil(timeout: 10) { (try? self.click(1000, 650, by: self.agent))?.isError == false })
            let typed = try? self.agent.answer(
                "type_text", ["vm": self.spec.id.description, "text": "echo control-held\n", "method": "keys"])
            XCTAssertEqual(typed?.isError, false, typed?.text ?? "")
        }

        expectConsole("\ncontrol-held")
        XCTAssertTrue((try UITestSupport.osmates("vm", "info", spec.id.description)).contains("is driving"))
    }

    func testScreenshotsShowNoAgentPointer() throws {
        XCTAssertFalse(try click(1000, 650, by: agent).isError)
        XCTAssertTrue(agentPointer.waitForExistence(timeout: 5))
        let (image, _) = try agentScreenshot(agent)
        let background = Self.channels(image, 1200, 750)

        let pixels = guestPixels(of: agentPointer.frame, width: 1280, height: 800)
        for x in pixels.x {
            for y in pixels.y {
                XCTAssertTrue(Self.near(Self.channels(image, x, y), background, within: 8), "pixel \(x), \(y)")
            }
        }
    }
}

// Opt in, on a signed-in Windows machine with Notepad in front: OSMATES_UITEST_AGENT_MACHINE names it.
final class LibraryAgentControlUITests: MachineWindowUITestCase {
    override func setUp() async throws {
        let name = ProcessInfo.processInfo.environment["OSMATES_UITEST_AGENT_MACHINE"] ?? ""
        try XCTSkipIf(name.isEmpty, "OSMATES_UITEST_AGENT_MACHINE names a running Windows machine with Notepad")
        machineName = name
        let listed = try XCTUnwrap(UITestSupport.status(of: name))
        spec = VirtualMachineSpec(
            id: listed.id, name: name, cpuCount: 1, memorySize: 1,
            boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/dev/null"))))
        worker = XCUIApplication(url: Self.workerApp)
        work = FileManager.default.temporaryDirectory.appending(path: "osmates-ui-\(UUID().uuidString.prefix(8))")
    }

    // The machine is the person's: the test leaves it running.
    override func tearDown() async throws {
        spec = nil
        try await super.tearDown()
    }

    func testTakesControlOfNotepadAndGivesItBack() throws {
        let agent = try UITestSupport.mcpSession(on: machineName)
        defer { agent.end() }
        let log = try WorkerLog()
        defer { log.end() }
        let id = spec.id.description
        XCTAssertFalse(try click(640, 400, by: agent).isError)
        bringFinderForward()
        let typing = try agent.start(
            "type_text", ["vm": id, "text": String(repeating: "x", count: 1000), "method": "keys"])
        Thread.sleep(forTimeInterval: 3)

        display.click()

        let tookControl = try XCTUnwrap(log.time(of: "took control"))
        let reply = try agent.reply(to: typing, of: "type_text")
        XCTAssertTrue(reply.isError)
        XCTAssertLessThan(reply.arrived.timeIntervalSince(tookControl), 1)
        display.typeKey("a", modifierFlags: .control)
        display.typeKey("c", modifierFlags: .control)
        let copied = try agent.answer("vm_read_clipboard", ["vm": id]).text.filter { $0 == "x" }.count
        Thread.sleep(forTimeInterval: 2)
        display.typeKey("c", modifierFlags: .control)
        XCTAssertEqual(try agent.answer("vm_read_clipboard", ["vm": id]).text.filter { $0 == "x" }.count, copied)
        XCTAssertTrue(try agent.answer("type_text", ["vm": id, "text": "agent", "method": "keys"]).isError)
        display.typeText("person")
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                (try? agent.answer("screen_text", ["vm": id]).text.contains("person")) == true
            })

        window.descendants(matching: .any)["control.resume"].click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                (try? agent.answer("type_text", ["vm": id, "text": "agent", "method": "keys"]))?.isError == false
            })
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                (try? agent.answer("screen_text", ["vm": id]).text.contains("agent")) == true
            })
        XCTAssertFalse(try click(640, 400, by: agent).isError)
        XCTAssertTrue(agentPointer.waitForExistence(timeout: 5))
        let screen = XCUIScreen.main.screenshot().image
        let (image, _) = try agentScreenshot(agent)
        let arrow = agentPointer.frame
        let seen = VirtualizationAgentControlUITests.color(
            of: screen, at: CGPoint(x: arrow.minX + 6, y: arrow.minY + 12))
        // The screenshot spans the whole display at its own scale.
        let pixel = guestPixels(
            of: CGRect(x: arrow.minX + 6, y: arrow.minY + 12, width: 1, height: 1), width: image.pixelsWide,
            height: image.pixelsHigh)
        let agentSees = Self.channels(image, pixel.x.lowerBound, pixel.y.lowerBound)
        XCTAssertEqual(seen.count, 3)
        XCTAssertEqual(agentSees.count, 3)
        XCTAssertFalse(Self.near(agentSees, seen, within: 40), "\(agentSees) \(seen)")
    }
}
