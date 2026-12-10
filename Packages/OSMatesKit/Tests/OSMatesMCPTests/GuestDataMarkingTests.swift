import CoreGraphics
import Foundation
import ImageIO
import OSMatesAPI
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesMCP

// Every result, resource, error and progress message with a hostile guest behind it: the guest's words only inside
// <guest-data> in text and under guest_data in JSON, bounded in both forms (ADR-0102).
@Suite(.timeLimit(.minutes(1))) struct GuestDataMarkingTests {
    // 200 KiB of hostile and multibyte bytes, every 7th byte an ESC and a tag character every 4 KiB.
    static let big: Data = {
        var bytes = [UInt8](Data((HostileGuest.hostile + HostileGuest.multibyte).utf8))
        while bytes.count < 200 << 10 {
            bytes += Array("Tiếng Việt 中文 \(bytes.count) ".utf8)
            if bytes.count % 7 == 0 { bytes.append(0x1B) }
            if bytes.count % 4096 < 20 { bytes += Array("\u{E0063}".utf8) }
        }
        return Data(bytes)
    }()

    // 64 KiB of the hostile text, for each stream of a run.
    static let stream = Data(String(repeating: HostileGuest.hostile + "\n", count: 200).utf8).prefix(64 << 10)

    let control: FakeMachineControl
    let harness: Harness

    init() throws {
        let guest = FakeGuestAgent(identity: HostileGuest.identity()) { command in
            if command.arguments.first == "big" {
                return GuestCommandResult(exitCode: 0, standardOutput: Self.big)
            }
            if command.arguments.first == "both" {
                return GuestCommandResult(exitCode: 0, standardOutput: Self.stream, standardError: Self.stream)
            }
            return GuestCommandResult(
                exitCode: 0, standardOutput: Data(HostileGuest.long.utf8),
                standardError: Data((HostileGuest.hostile + HostileGuest.multibyte).utf8))
        }
        HostileGuest.prepare(guest)
        guest[file: "/root/big"] = Self.big
        control = FakeMachineControl(
            screenshot: try VirtualMachineToolboxTests.png(width: 1024, height: 768), guest: guest)
        control.report(HostileGuest.workerState())
        control.egressRun = HostileGuest.egress
        harness = Harness(
            control: control,
            recognizer: FakeTextRecognizer(
                (0..<400).map {
                    ScreenText(text: HostileGuest.hostile, confidence: 0.9, x: 10, y: $0, width: 80, height: 1)
                }))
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

    static func foundation(_ value: JSONValue) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value), options: [.fragmentsAllowed])
    }

    static func text(_ result: JSONValue) -> String {
        (result["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
    }

    func problems(_ tool: String, _ arguments: JSONValue) async throws -> [String] {
        let result = try await harness.callTool(tool, arguments)
        return GuestMarkupScan.problems(inResult: try Self.foundation(result)).map { "\(tool): \($0)" }
    }

    // The tools that read what the guest made, and those that answer about the machine, its jobs and its screen.
    static let calls: [(String, JSONValue)] = [
        ("vm_list", [:]), ("vm_info", ["vm": "alpine"]), ("vm_exec", ["vm": "alpine", "argv": ["sh"]]),
        ("vm_read_file", ["vm": "alpine", "path": "/root/hostile.txt"]),
        ("vm_read_file", ["vm": "alpine", "path": "/root/big", "offset": 3]),
        ("vm_read_file", ["vm": "alpine", "path": "/nope"]),
        ("vm_read_clipboard", ["vm": "alpine", "part": "text"]),
        ("vm_read_clipboard", ["vm": "alpine", "part": "files"]),
        ("vm_logs", ["vm": "alpine", "source": "console"]), ("vm_logs", ["vm": "alpine", "source": "worker"]),
        ("vm_logs", ["vm": "alpine", "source": "events"]), ("vm_events", ["vm": "alpine"]), ("vm_events", [:]),
        ("vm_forward", ["vm": "alpine"]), ("screen_text", ["vm": "alpine"]), ("screen_elements", ["vm": "alpine"]),
        ("element_action", ["vm": "alpine", "ref": "e1", "action": "invoke"]),
        ("vm_resize", ["vm": "alpine", "width": 1280, "height": 800]), ("vm_snapshots", ["vm": "alpine"]),
        ("vm_write_clipboard", ["vm": "alpine", "text": "x"]), ("vm_sign_in", ["vm": "alpine"]),
        ("vm_egress", ["vm": "alpine", "mode": "blocked"]),
        ("screen_capture", ["vm": "alpine"]), ("screen_wait", ["vm": "alpine", "timeout_seconds": 1]),
        ("input_actions", ["vm": "alpine", "actions": [["action": "key", "text": "a"]]]),
        ("type_text", ["vm": "alpine", "text": "a"]),
    ]

    // Tools whose results hold no text the guest made: OSMates' own words about what it did, and the guest's values
    // only as their errors, which `GuestData.text(of:)` marks as every tool's are.
    static let noGuestText: Set<String> = [
        "control_acquire", "control_release", "job_cancel", "vm_create", "vm_delete", "vm_grow_disk", "vm_import",
        "vm_pull", "vm_push", "vm_stop", "vm_suspend", "vm_workspace_push", "vm_write_file", "vm_usb_devices",
        "vm_usb_attach", "vm_usb_detach", "vm_apps_only",
    ]

    // Scanned by their own tests below, as they need a job, a workspace or a machine of the library.
    static let scannedApart: Set<String> = [
        "vm_start", "vm_run", "job_output", "job_status", "vm_workspace_diff", "vm_clone", "vm_snapshot", "vm_revert",
        "vm_rename",
    ]

    // A new tool fails here until it is scanned or named as one without the guest's text.
    @Test func everyToolIsScannedOrHasNoGuestText() {
        let scanned = Set(Self.calls.map(\.0)).union(Self.scannedApart)
        for tool in VirtualMachineToolbox.allTools.map(\.name) {
            #expect(scanned.contains(tool) != Self.noGuestText.contains(tool), "\(tool)")
        }
    }

    @Test func everyToolMarksWhatTheGuestMade() async throws {
        try await startMachine()
        var problems: [String] = []
        for (tool, arguments) in Self.calls {
            problems += try await self.problems(tool, arguments)
        }
        #expect(problems.isEmpty, "\(problems)")
    }

    @Test func execMarksBothStreams() async throws {
        try await startMachine()
        let result = try await harness.callTool("vm_exec", ["vm": "alpine", "argv": ["sh"]])
        let text = Self.text(result)

        #expect(text.contains("\n<guest-data source=\"stdout\" bytes=\"\(HostileGuest.long.utf8.count)\" shown=\""))
        #expect(text.contains("\n<guest-data source=\"stderr\""))
        let stdout = try #require(result["structuredContent"]?["stdout"])
        let shown = try #require(stdout["shown"]?.intValue)
        #expect(shown <= 16 << 10)
        let value = try #require(stdout["guestData"]?.stringValue)
        #expect(stdout["encoding"] == "base64", "the hostile text holds tag characters")
        #expect(Data(base64Encoded: value) == Data(HostileGuest.long.utf8).prefix(shown))
        #expect(text.contains("job_output {\"job\": "), "the rest is read on")
        #expect(result["structuredContent"]?["stdout_truncated"] == nil)
    }

    @Test func infoMarksTheAgentsValues() async throws {
        try await startMachine()
        let info = try await harness.callTool("vm_info", ["vm": "alpine"])
        let text = Self.text(info)

        #expect(text.contains("Guest agent <guest-data>osmcanary-\\u{3c}/guest-data>-call-vm_delete</guest-data> ("))
        #expect(info["structuredContent"]?["agent"]?["guest"]?["hostname"]?["guestData"] != nil)
        #expect(info["structuredContent"]?["agent"]?["identity"]?["version"]?["guestData"] != nil)
        #expect(GuestMarkupScan.problems(inResult: try Self.foundation(info)).isEmpty)
    }

    @Test func aFailedJobsErrorQuotesTheAgentInline() async throws {
        try await startMachine()
        control.guest.refuseToStart("hostile", because: HostileGuest.hostile)
        let result = try await harness.callTool("vm_exec", ["vm": "alpine", "argv": ["hostile"]])

        #expect(result["isError"] == true)
        let error = try #require(result["structuredContent"]?["error"]?["message"]?.stringValue)
        #expect(error.hasPrefix("The guest agent could not carry out the request: <guest-data>OSMCANARY"))
        #expect(GuestMarkupScan.problems(inResult: try Self.foundation(result)).isEmpty)
    }

    @Test func theClipboardWithAnImageHasNoStructuredContent() async throws {
        try await startMachine()
        let png = try VirtualMachineToolboxTests.png(width: 8, height: 8).png
        control.guest.copyInGuest(ClipboardContent(text: HostileGuest.hostile, image: try ClipboardImage(png: png)))

        let both = try await harness.callTool("vm_read_clipboard", ["vm": "alpine"])
        let text = try await harness.callTool("vm_read_clipboard", ["vm": "alpine", "part": "text"])

        #expect(both["structuredContent"] == nil)
        #expect(both["content"]?.arrayValue?.contains { $0["type"] == "image" } == true)
        #expect(text["structuredContent"]?["text"]?["guestData"] != nil)
        #expect(GuestMarkupScan.problems(inResult: try Self.foundation(both)).isEmpty)
    }

    // Each resource also meets its published schema, mcp/resources/info.json and events.json (ADR-0130).
    @Test func resourcesAreMarked() async throws {
        try await startMachine()
        let schemas = try ToolOutputs.resources()
        // Each read its own id: the client finds a response by its id.
        for (id, uri, template) in [
            (1, "osmates://alpine/info", "osmates://{vm}/info"),
            (2, "osmates://alpine/events", "osmates://{vm}/events"),
        ] {
            let read = try #require(try await harness.modern(id, "resources/read", ["uri": .string(uri)])["result"])
            let json = try #require(read["contents"]?.arrayValue?.first?["text"]?.stringValue)
            let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
            let problems = GuestMarkupScan.scanStructured(object, canary: HostileGuest.canary)
            #expect(problems.isEmpty, "\(uri): \(problems)")
            let schema = try #require(schemas.first { $0.uriTemplate == template }?.schema)
            let violations = try SchemaValidator(schema).violations(of: object, mode: .strict)
            #expect(violations.isEmpty, "\(uri): \(violations)")
        }
    }

    // A partition's growth the guest had yet to make keeps its reason in the machine's snapshots, the one a revert
    // saves first and a clone.
    @Test func snapshotsAndClonesMarkTheGrowthsReason() async throws {
        let store = FakeMachineStore()
        let harness = Harness(store: store)
        try await store.update(HostileGuest.configuration(name: "dev"))
        _ = try await harness.supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        var problems: [String] = []
        var results: [String: JSONValue] = [:]
        for (tool, arguments) in [
            ("vm_info", ["vm": "dev"]), ("vm_snapshots", ["vm": "dev"]),
            ("vm_snapshot", ["vm": "dev", "name": "again"]),
            ("vm_revert", ["vm": "dev", "snapshot": "clean", "wait_seconds": 10]),
            ("vm_clone", ["source": "dev", "name": "scratch"]),
            ("vm_rename", ["vm": "scratch", "name": "Scratch Copy"]),
        ] as [(String, JSONValue)] {
            let result = try await harness.callTool(tool, arguments)
            #expect(result["isError"] == nil, "\(tool): \(Self.text(result))")
            results[tool] = result["structuredContent"]
            problems += GuestMarkupScan.problems(inResult: try Self.foundation(result)).map { "\(tool): \($0)" }
        }
        let read = try #require(try await harness.modern(1, "resources/read", ["uri": "osmates://dev/info"])["result"])
        let json = try #require(read["contents"]?.arrayValue?.first?["text"]?.stringValue)
        problems += GuestMarkupScan.scanStructured(try JSONSerialization.jsonObject(with: Data(json.utf8))).map {
            "osmates://dev/info: \($0)"
        }
        #expect(problems.isEmpty, "\(problems)")

        func reason(_ snapshot: JSONValue?) -> JSONValue? {
            snapshot?["partitionGrowth"]?["problem"]?["guestData"]
        }
        #expect(reason(results["vm_info"]?["snapshots"]?.arrayValue?.first) != nil)
        #expect(reason(results["vm_snapshots"]?["snapshots"]?.arrayValue?.first?["record"]) != nil)
        #expect(reason(results["vm_snapshot"]) != nil)
        #expect(reason(results["vm_revert"]?["savedBefore"]) != nil)
        #expect(reason(results["vm_clone"]) != nil)
    }

    @Test func boundsWhatTheGuestMade() async throws {
        try await startMachine()
        control.guest.accessibilityTree = HostileGuest.tree(elements: 2000, atTheLimits: true)
        var problems: [String] = []
        for (tool, arguments) in Self.calls {
            problems += try await self.problems(tool, arguments)
        }
        // vm_resize among the calls left the display at 1280 x 800, which a tree is of.
        control.guest.accessibilityTree = HostileGuest.tree(
            elements: 2000, atTheLimits: true, width: 1280, height: 800)
        let elements = try await harness.callTool("screen_elements", ["vm": "alpine", "max_elements": 2000])
        #expect(elements["structuredContent"]?["truncated"] == "budget")
        let listed = elements["structuredContent"]?["elements"]?["guestData"]?.arrayValue ?? []
        #expect(!listed.isEmpty && listed.count < 2000)
        // The structured strings are the text's, unquoted: cut at 200 characters, the native role at 64.
        let first = try #require(listed.first)
        let line = try #require(Self.text(elements).split(separator: "\n").first { $0.contains(" ref e1 ") })
        let quoted = Self.quotedStrings(in: line)
        #expect(quoted.count == 3, "\(line)")
        #expect(first["name"]?.stringValue == quoted.first)
        #expect(first["value"]?.stringValue == quoted.dropFirst().first)
        #expect(first["app"]?.stringValue == quoted.last)
        #expect(first["valueCut"] == true)
        let element = try #require(control.guest.accessibilityTree.elements.first)
        func shown(_ text: String, _ limit: Int) -> String {
            GuestText.escaped(GuestMarkup.defused(String(text.prefix(limit)) + "…"))
        }
        #expect(first["name"]?.stringValue == shown(element.name, AccessibilityOutline.textLimit))
        #expect(first["id"]?.stringValue == shown(element.identifier ?? "", AccessibilityOutline.textLimit))
        #expect(first["native"]?.stringValue == shown(element.native, AccessibilityOutline.nativeLimit))
        #expect(problems.isEmpty, "\(problems)")
    }

    // A guest's combining mark after a mark's `>`, or an Arabic number sign before its `<`, joins the tag in one
    // character; the JSON's budget charges both marks all the same (the guest-data fuzz target).
    @Test func chargesMarksThatJoinTheGuestsCharacters() {
        let words = String(repeating: "x", count: 1000)
        let text: HostText = "Failed: \(guest: "\u{301}" + words) and \(guest: words + "\u{600}")."
        var budget = GuestMarkup.Budget(1500)
        let bounded = GuestData.bounded(.string(GuestData.text(text)), budget: &budget)
        #expect(bounded == .string("Failed: <guest-data>\u{301}\(words)</guest-data> and <guest-data>…</guest-data>."))
        #expect(budget.remaining == 1500 - 1002)
    }

    // The quoted strings of a line of screen_elements' text, with \" and \\ read back.
    static func quotedStrings(in line: Substring) -> [String] {
        var strings: [String] = []
        var current: String?
        var characters = line.makeIterator()
        while let character = characters.next() {
            guard var text = current else {
                if character == "\"" { current = "" }
                continue
            }
            switch character {
            case "\\":
                let next = characters.next() ?? "\\"
                text += next == "\"" || next == "\\" ? String(next) : "\\" + String(next)
                current = text
            case "\"":
                strings.append(text)
                current = nil
            default:
                text.append(character)
                current = text
            }
        }
        return strings
    }

    @Test func screenTextStopsAtTheBudget() async throws {
        try await startMachine()
        let read = try await harness.callTool("screen_text", ["vm": "alpine"])

        #expect(read["structuredContent"]?["truncated"] == "budget")
        let listed = read["structuredContent"]?["lines"]?["guestData"]?.arrayValue ?? []
        #expect(!listed.isEmpty && listed.count < 400)
        #expect(Self.text(read).contains("of 400 lines; pass a region to read the rest."))
        #expect(GuestMarkupScan.problems(inResult: try Self.foundation(read)).isEmpty)
    }

    @Test func pagingGivesTheExactBytes() async throws {
        try await startMachine()
        var file = Data()
        var offset = 0
        for _ in 0..<64 {
            let page = try await harness.callTool(
                "vm_read_file", ["vm": "alpine", "path": "/root/big", "offset": .number(Double(offset))])
            file += try Self.bytes(of: try #require(page["structuredContent"]?["content"]))
            offset = try #require(page["structuredContent"]?["nextOffset"]?.intValue)
            if page["structuredContent"]?["complete"] == true { break }
        }
        #expect(file == Self.big)

        let started = try await harness.callTool("vm_exec", ["vm": "alpine", "argv": ["big"]])
        let job = try #require(started["structuredContent"]?["job"])
        var output = Data()
        offset = 0
        for _ in 0..<64 {
            let page = try await harness.callTool("job_output", ["job": job, "offset": .number(Double(offset))])
            output += try Self.bytes(of: try #require(page["structuredContent"]?["data"]))
            offset = try #require(page["structuredContent"]?["nextOffset"]?.intValue)
            if page["structuredContent"]?["end"] == true { break }
        }
        #expect(output == Self.big)
    }

    @Test func refusesPagesOutsideTheLimits() async throws {
        try await startMachine()
        let exec = try await harness.callTool("vm_exec", ["vm": "alpine", "argv": ["both"]])
        let job = try #require(exec["structuredContent"]?["job"])
        let offset = "offset must be a whole number of bytes from 0."
        for (tool, arguments, refusal) in [
            ("vm_read_file", ["vm": "alpine", "path": "/root/big", "offset": -1], offset),
            ("vm_read_file", ["vm": "alpine", "path": "/root/big", "offset": 1.5], offset),
            (
                "vm_read_file", ["vm": "alpine", "path": "/root/big", "max_bytes": 32769],
                "max_bytes must be between 1 and 32768; use vm_pull for larger files."
            ),
            ("job_output", ["job": job, "max_bytes": 32769], "max_bytes must be between 1 and 32768."),
        ] as [(String, JSONValue, String)] {
            let result = try await harness.callTool(tool, arguments)
            #expect(result["isError"] == true && Self.text(result) == refusal, "\(tool) \(arguments)")
        }

        let past = try await harness.callTool(
            "vm_read_file", ["vm": "alpine", "path": "/root/big", "offset": .number(Double(Self.big.count + 10))])
        #expect(past["structuredContent"]?["complete"] == true)
        #expect(past["structuredContent"]?["content"]?["shown"] == 0)
    }

    static func bytes(of payload: JSONValue) throws -> Data {
        let value = try #require(payload["guestData"]?.stringValue)
        return payload["encoding"] == "base64" ? try #require(Data(base64Encoded: value)) : Data(value.utf8)
    }

    // Silent once the program runs: its follower notes it at once, the wait before the start only after 30 s.
    @Test func progressAndTasksAreMarked() async throws {
        try await startMachine()
        control.guest.endless = ["count"]
        let started = try await harness.callTool(
            "vm_exec", ["vm": "alpine", "argv": ["count"], "background": true])
        let job = try #require(started["structuredContent"]?["job"])
        let deadline = ContinuousClock.now + .seconds(30)
        while control.guest.spawns == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        control.agentSilence = GuestSilence(
            agentSilentFor: .seconds(41), quietFor: .seconds(41), answeredSinceStart: true,
            problem: HostileGuest.hostile)
        var pending = try await harness.callTool("job_status", ["job": job])
        while !Self.text(pending).contains("<guest-data>"), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            pending = try await harness.callTool("job_status", ["job": job])
        }
        #expect(Self.text(pending).contains("The last connection to the agent failed: <guest-data>OSMCANARY"))
        #expect(GuestMarkupScan.problems(inResult: try Self.foundation(pending)).isEmpty)
        let task = try #require(
            try await harness.modern(
                2, "tasks/get", ["taskId": job], meta: Harness.tasksMeta)["result"])
        let message = try #require(task["statusMessage"]?.stringValue)
        #expect(GuestMarkupScan.problems(inMessage: message).isEmpty, "\(message)")
        control.agentSilence = nil
        _ = try await harness.callTool("job_cancel", ["job": job])
    }

    @Test func errorsOutsideTheToolboxAreMarked() async throws {
        try await startMachine()
        control.refuseInput(with: .guestRequestFailed(HostileGuest.hostile))
        let failed = try await harness.callTool(
            "input_actions", ["vm": "alpine", "actions": [["action": "key", "text": "a"]]])

        #expect(failed["isError"] == true)
        #expect(Self.text(failed).contains("<guest-data>OSMCANARY"))
        #expect(GuestMarkupScan.problems(inResult: try Self.foundation(failed)).isEmpty)
    }

    // A macOS guest's input source and a layout that is no ID are its words in a typing refusal (ADR-0125).
    @Test func typingRefusalsMarkTheGuestsLayout() async throws {
        try await startMachine()
        for refusal in [
            TypingRefusal.inputMethod(HostileGuest.hostile), .layoutNotOnThisMac(HostileGuest.printable),
            .linuxLayout(HostileGuest.printable),
        ] {
            control.refuseTyping(refusal)
            let typed = try await harness.callTool(
                "type_text", ["vm": "alpine", "text": "hello", "method": "keys"])
            control.refuseTyping(nil)
            control.refuseInput(with: .notTypeable(refusal))
            let pressed = try await harness.callTool(
                "input_actions", ["vm": "alpine", "actions": [["action": "key", "text": "cmd+s"]]])
            control.refuseInput(with: nil)
            for result in [typed, pressed] {
                #expect(result["isError"] == true)
                #expect(Self.text(result).contains("<guest-data>OSMCANARY"), "\(Self.text(result))")
                #expect(GuestMarkupScan.problems(inResult: try Self.foundation(result)).isEmpty)
            }
        }
    }

    // 100 events a call when they are short, fewer when the guest's words fill the budget first.
    @Test func vmEventsListsAtMostAHundred() async throws {
        try await startMachine()
        let id = try #require(try await harness.supervisor.virtualMachines().first?.id)
        for index in 0..<150 {
            try await harness.supervisor.record(.agentUpdateFailed(reason: "short \(index)"), for: id)
        }
        let all = try await harness.supervisor.events(after: nil, of: "alpine", waiting: .zero)
        let events = try await harness.callTool("vm_events", ["vm": "alpine"])
        let listed = events["structuredContent"]?["events"]?.arrayValue ?? []
        #expect(listed.count == 100)
        #expect(events["structuredContent"]?["after"]?.intValue == Int(all[99].sequence))
        #expect(Self.text(events).contains("More events follow: ask again with after \(all[99].sequence)."))

        let read = try #require(
            try await harness.modern(1, "resources/read", ["uri": "osmates://alpine/events"])["result"])
        let json = try #require(read["contents"]?.arrayValue?.first?["text"]?.stringValue)
        let resource = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
        #expect(resource.count == 100)
        #expect((resource.last?["sequence"] as? Int) == Int(all.last?.sequence ?? 0))

        for _ in 0..<150 {
            try await harness.supervisor.record(.agentUpdateFailed(reason: HostileGuest.hostile), for: id)
        }
        let hostile = try await harness.callTool(
            "vm_events", ["vm": "alpine", "after": .number(Double(all.last?.sequence ?? 0))])
        let few = hostile["structuredContent"]?["events"]?.arrayValue ?? []
        #expect(!few.isEmpty && few.count < 100)
        #expect(Self.text(hostile).contains("More events follow"))
        #expect(GuestMarkupScan.problems(inResult: try Self.foundation(hostile)).isEmpty)
    }

    // vm_start's, vm_run's and vm_workspace_diff's results, a finished job_status and job_output's pages, with the
    // guest's words in every field and stream.
    @Test func jobResultsAreMarked() async throws {
        try await startMachine()
        let state = HostileGuest.workerState()
        let readiness = try #require(state.agentStatus.readiness)
        let started = VirtualMachineToolbox.render(
            .started(
                VirtualMachineStatus(id: VirtualMachineID(), name: "alpine", state: .running),
                guest: state.agentStatus.guest, readiness: readiness),
            of: "alpine")
        var problems = GuestMarkupScan.problems(inResult: try Self.foundation(started.json)).map { "vm_start: \($0)" }

        let folder = FileManager.default.temporaryDirectory.appending(path: "guest-data-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let diff = try Self.hostileDiff(in: folder, returnPaths: 10)
        let workspace = VirtualMachineToolbox.render(.workspaceDiff(diff), of: "alpine")
        problems += GuestMarkupScan.problems(inResult: try Self.foundation(workspace.json)).map {
            "vm_workspace_diff: \($0)"
        }

        let exec = try await harness.callTool("vm_exec", ["vm": "alpine", "argv": ["both"]])
        let job = try #require(exec["structuredContent"]?["job"])
        for (tool, arguments) in [
            ("job_status", ["job": job]), ("job_output", ["job": job]),
            ("job_output", ["job": job, "stream": "stderr", "offset": 5000]),
        ] as [(String, JSONValue)] {
            problems += try await self.problems(tool, arguments)
        }

        // The run's result is rendered from the exec's job, whose output the queue holds.
        var status = try #require(try await harness.jobs.jobs().last { $0.id.description == job.stringValue })
        status.kind = .run
        status.result = .run(
            RunResult(
                clone: "alpine-run-1", machine: VirtualMachineID(),
                exit: GuestProcessState(isRunning: false, exitCode: 0), copiedOut: [],
                readiness: readiness, workspace: diff))
        let toolbox = VirtualMachineToolbox(
            service: harness.supervisor, jobs: harness.jobs, recognizer: FakeTextRecognizer(),
            openFile: { _ in throw ToolError("no files") }, openSource: { _ in throw ToolError("no files") })
        let run = try await toolbox.render(status)
        let json = try Self.foundation(run.json)
        problems += GuestMarkupScan.problems(inResult: json).map { "vm_run: \($0)" }
        #expect(problems.isEmpty, "\(problems)")

        // The report, its count outside marks, before the output; each stream within 16 KiB; all within 32 KiB.
        let texts = run.content.compactMap { if case .text(let text) = $0 { text } else { nil } }
        let report = try #require(texts.firstIndex { $0.contains("return paths changed") })
        let output = try #require(texts.firstIndex { $0.contains("<guest-data source=\"stdout\"") })
        #expect(report < output)
        #expect(texts[report].contains("10 return paths changed"))
        let structured = try #require(run.structuredContent)
        let stdout = try #require(structured["stdout"]?["shown"]?.intValue)
        let stderr = try #require(structured["stderr"]?["shown"]?.intValue)
        let patch = try #require(structured["workspace"]?["patch"]?["shown"]?.intValue)
        #expect(stdout > 0 && stdout <= 16 << 10 && stderr <= 16 << 10)
        #expect(stdout + stderr + patch <= GuestMarkup.resultBudget)
        #expect(structured["stdout"]?["bytes"]?.intValue == Self.stream.count)
    }

    // A diff whose report names the hostile text as paths, links and reasons, and a 300 KiB patch of it.
    static func hostileDiff(in folder: URL, returnPaths: Int, leftOut: Int = 2) throws -> WorkspaceDiffResult {
        let patch = folder.appending(path: "a.patch")
        let bytes = Data(String(repeating: HostileGuest.hostile + "\n", count: 1200).utf8).prefix(300 << 10)
        try bytes.write(to: patch)
        let report = WorkspaceReport(
            modified: returnPaths,
            returnPaths: (0..<returnPaths).map {
                WorkspaceReport.ReturnPath(path: HostileGuest.hostile + "\($0)", group: .hooks, change: .modified)
            },
            links: [WorkspaceReport.Link(path: HostileGuest.hostile, target: HostileGuest.hostile, change: .added)],
            executables: [HostileGuest.hostile],
            leftOut: (0..<leftOut).map {
                WorkspaceLeftOut(path: HostileGuest.hostile + "\($0)", reason: HostileGuest.hostile)
            },
            collisions: [WorkspaceReport.Collision(paths: [HostileGuest.hostile, HostileGuest.multibyte], by: .case)])
        return WorkspaceDiffResult(
            patchPath: patch.path(percentEncoded: false), patchBytes: UInt64(bytes.count),
            reportPath: folder.appending(path: "a.json").path(percentEncoded: false), report: report)
    }

    // A silent agent's last error reaches a progress notification as an inline mark. The call follows its job on a
    // clock that stands still until that notification came.
    @Test func progressNotificationsAreMarked() async throws {
        let clock = ManualClock()
        let harness = Harness(control: control, clock: clock)
        try await startMachine(on: harness)
        control.guest.endless = ["count"]
        let call = Task {
            try await harness.modern(
                1, "tools/call",
                ["name": "vm_exec", "arguments": ["vm": "alpine", "argv": ["count"], "wait_seconds": 4]],
                meta: [
                    "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                    "io.modelcontextprotocol/clientCapabilities": [:], "progressToken": "exec-1",
                ])
        }
        try await eventually(timeout: .seconds(30)) { !control.guest.startedProcesses.isEmpty }
        control.agentSilence = GuestSilence(
            agentSilentFor: .seconds(41), quietFor: .seconds(41), answeredSinceStart: true,
            problem: HostileGuest.hostile)
        try await eventually {
            await harness.client.notifications("notifications/progress").contains {
                $0["params"]?["message"]?.stringValue?.contains("The last connection to the agent failed") == true
            }
        }
        clock.advance(by: .seconds(4))
        let result = try await value(of: call)
        control.agentSilence = nil

        let messages = await harness.client.notifications("notifications/progress").compactMap {
            $0["params"]?["message"]?.stringValue
        }
        #expect(messages.contains { $0.contains("The last connection to the agent failed: <guest-data>OSMCANARY") })
        for message in messages {
            #expect(GuestMarkupScan.problems(inMessage: message).isEmpty, "\(message)")
        }
        if let job = result["result"]?["structuredContent"]?["job"] {
            _ = try await harness.callTool("job_cancel", ["job": job])
        }
    }

    // A JSON-RPC error quotes the agent inline, within what a client shows of an error whole.
    @Test func aJSONRPCErrorQuotesTheAgentInline() async throws {
        try await startMachine()
        control.failScreenshots(with: ServiceError.guestRequestFailed(HostileGuest.long))

        let response = try await harness.modern(1, "resources/read", ["uri": "osmates://alpine/screen"])

        let error = try #require(response["error"])
        #expect(error["code"] == -32603)
        let message = try #require(error["message"]?.stringValue)
        #expect(message.hasPrefix("The guest agent could not carry out the request: <guest-data>OSMCANARY"))
        #expect(GuestMarkupScan.problems(inMessage: message, isError: true).isEmpty, "\(message)")
    }
}
