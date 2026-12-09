import CryptoKit
import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesGuestAgent

// The host's side of the agent protocol against what a guest's agent sends, and its capture, input and DNS
// connections (ADR-0032, ADR-0103, ADR-0174, ADR-0175, ADR-0015).
enum GuestAgentFuzzTargets {
    static let all: [FuzzTarget] = [
        AgentFramesFuzz.target, AgentRepliesFuzz.target, CaptureFramesFuzz.target, InputLightsFuzz.target,
        DNSQueriesFuzz.target,
    ]
    static let names = all.map(\.name)

    static func named(_ name: String) -> FuzzTarget {
        guard let target = all.first(where: { $0.name == name }) else { fatalError("no fuzz target named \(name)") }
        return target
    }
}

// Each target in a child of its own, at most OSMATES_FUZZ_JOBS at once; `make test` runs it after the unit tests.
@Suite struct GuestAgentFuzzTests {
    @Test(
        .timeLimit(.minutes(FuzzCampaign.timeLimitMinutes(of: GuestAgentFuzzTargets.names))),
        arguments: GuestAgentFuzzTargets.names)
    func survives(_ name: String) async throws {
        guard let campaign = try FuzzCampaign.make(for: GuestAgentFuzzTargets.named(name)) else { return }
        let survived = await FuzzCampaign.slots.run {
            await #expect(processExitsWith: .success) { [campaign = campaign as FuzzCampaign] in
                FuzzRunner.run(GuestAgentFuzzTargets.named(campaign.target), campaign)
            } != nil
        }
        guard survived else {
            let finding = try FuzzRunner.finding(of: campaign)
            Attachment.record(finding.input, named: "\(name)-\(finding.kind.rawValue).bin")
            Attachment.record(finding.standardError, named: "\(name)-stderr.txt")
            Issue.record(Comment(rawValue: finding.issue))
            return
        }
        if campaign.seconds != nil {
            for line in FuzzRunner.summary(of: campaign) { print(line) }
        }
        FuzzRunner.removeWork(of: campaign)
    }

    @Test(.enabled(if: FuzzCampaign.replay != nil)) func replays() throws {
        guard let (name, file) = FuzzCampaign.replay, GuestAgentFuzzTargets.names.contains(name) else { return }
        try FuzzRunner.replay(GuestAgentFuzzTargets.named(name), file: file)
    }

    @Test(.enabled(if: FuzzCampaign.writesSeeds)) func writesSeeds() throws {
        for target in GuestAgentFuzzTargets.all {
            try FuzzCorpus.write(target.seeds, of: target.name)
        }
    }

    @Test func everyTargetHasACorpus() throws {
        for name in GuestAgentFuzzTargets.names {
            #expect(try !FuzzCorpus.inputs(of: name).isEmpty, "\(name)")
        }
    }

    @Test func everyCorpusHasATarget() throws {
        #expect(FuzzCorpus.suites["GuestAgentFuzzTests"] == GuestAgentFuzzTargets.names)
        #expect(try FuzzCorpus.orphans() == [])
    }
}

// The agent's bytes as they arrive, in pieces of the sizes the input gives, cut into messages. Every message is
// within the protocol's limits, the messages are the stream's frames in order, and what stays is less than a frame.
enum AgentFramesFuzz {
    static let target = FuzzTarget(
        name: "agent-frames", maximumSize: 16384,
        words: [0, 1, 8, UInt64(GuestAgentChannel.maximumMessage), UInt64(GuestAgentChannel.maximumMessage) + 1],
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        var buffer = Data()
        var stream = Data()
        var taken = Data()
        while !input.isExhausted {
            let piece = Data(input.bytes(upTo: 4096))
            buffer.append(piece)
            stream.append(piece)
            let messages: [GuestAgentChannel.Message]
            do {
                messages = try GuestAgentChannel.takeMessages(from: &buffer)
            } catch {
                return
            }
            for message in messages {
                guard (1...GuestAgentChannel.maximumMessage).contains(message.json.count),
                    message.data.count <= GuestAgentChannel.maximumMessage
                else { fatalError("agent-frames: a message outside the protocol's limits") }
                taken.append(GuestAgentChannel.frame(message))
            }
            guard taken + buffer == stream else { fatalError("agent-frames: messages that are not the stream's") }
            if buffer.count >= 8 {
                let header = [UInt8](buffer.prefix(8))
                let json = header[0..<4].reduce(0) { $0 << 8 | Int($1) }
                let data = header[4..<8].reduce(0) { $0 << 8 | Int($1) }
                guard buffer.count - 8 < json + data else { fatalError("agent-frames: a whole message left behind") }
            }
        }
    }

    static func pieces(_ stream: Data, cuts: [Int]) -> [UInt8] {
        var program = FuzzProgram()
        var start = 0
        for cut in cuts + [stream.count] where cut > start {
            program.bytes([UInt8](stream[start..<min(cut, stream.count)]))
            start = min(cut, stream.count)
        }
        return program.bytes
    }

    // The bootstrap's hello and a reply with bytes, whole, a byte at a time and cut inside a header; a frame that
    // says it is too long.
    static var seeds: [FuzzSeed] {
        let hello = GuestAgentChannel.frame(AgentRepliesFuzz.hello)
        let output = GuestAgentChannel.frame(
            AgentRepliesFuzz.message(
                ["jsonrpc": "2.0", "id": 3, "result": ["offset": 0, "end": true]], Data("hi".utf8)))
        let both = hello + output
        return [
            FuzzSeed("whole", pieces(both, cuts: [])),
            FuzzSeed("bytes", pieces(both, cuts: Array(1..<both.count))),
            FuzzSeed("cut-headers", pieces(both, cuts: [3, hello.count + 5])),
            FuzzSeed("too-long", pieces(Data([0, 0x10, 0, 1, 0, 0, 0, 0]) + Data("{}".utf8), cuts: [])),
        ]
    }
}

// The client in the worker over a connection to an agent whose answers the input gives: its hello, then each
// request's reply, message or bytes, until the input ends and the agent hangs up. A program of calls as the host makes
// them for one feature: guest info, files, a process, the clipboard's text and image, an accessibility tree and the
// worker's reads of it, a tunnel, shares, a disk's growth, a network check, USB controllers, the session, a drag, the
// keyboard's layout and Rosetta's registration, then again as after a restore, and a Windows desktop's windows and
// apps with the worker's reads of them. Every call returns or throws ServiceError, and the input ends once the
// connection closed and the agent's thread ended.
enum AgentRepliesFuzz {
    typealias Message = GuestAgentChannel.Message

    enum Reply: Sendable {
        case message(Message)
        case raw(Data)
        case hangUp
    }

    enum Program: Int, CaseIterable {
        case hello, info, files, process, clipboard, tree, tunnel, shares, disk, network, controllers, session, drag
        // `windows` is BitLocker's and the device drivers' requests, which the Windows agent alone answers, and
        // `desktop` the apps-only view's windows and apps (ADR-0249).
        case keyboard, rosetta, host, locale, windows, desktop
    }

    // The guest's end, which answers each request with the next reply and hangs up once they run out, or once no
    // request follows a reply within `patience`: a reply cut short leaves the host waiting for the rest until its
    // deadline, minutes for some requests.
    final class Agent: Sendable {
        static let patience: Int32 = 250

        let host: FileHandle
        private let ended = DispatchSemaphore(value: 0)

        init(hello: Reply?, replies: [Reply]) {
            var descriptors: [Int32] = [0, 0]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { fatalError("agent-replies: no socket") }
            host = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
            let guest = descriptors[1]
            var on: Int32 = 1
            setsockopt(guest, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            let ended = ended
            Thread {
                defer {
                    close(guest)
                    ended.signal()
                }
                var waiting = replies
                var answered = false
                while !answered || Agent.requestFollows(on: guest),
                    let request = ScriptedAgent.readMessage(from: guest),
                    let object = try? JSONSerialization.jsonObject(with: request.json) as? [String: Any],
                    let method = object["method"] as? String
                {
                    let reply: Reply
                    if method == "hello" {
                        reply = hello ?? .message(AgentRepliesFuzz.hello)
                    } else {
                        guard !waiting.isEmpty else { return }
                        reply = waiting.removeFirst()
                    }
                    switch reply {
                    case .message(let message): ScriptedAgent.write(GuestAgentChannel.frame(message), to: guest)
                    case .raw(let bytes): ScriptedAgent.write(bytes, to: guest)
                    case .hangUp: return
                    }
                    answered = true
                }
            }.start()
        }

        static func requestFollows(on guest: Int32) -> Bool {
            var descriptor = pollfd(fd: guest, events: Int16(POLLIN), revents: 0)
            return poll(&descriptor, 1, Int32(patience)) > 0
        }

        func waitForItsEnd() {
            ended.wait()
        }
    }

    static func reply(_ input: inout FuzzInput) -> Reply {
        switch input.choice(4) {
        case 0, 1: .message(Message(json: Data(input.bytes(upTo: 65535)), data: Data(input.bytes(upTo: 65535))))
        case 2: .raw(Data(input.bytes(upTo: 4096)))
        default: .hangUp
        }
    }

    static let target = FuzzTarget(
        name: "agent-replies", maximumSize: 16384,
        words: [1, 2, 3, 4, 64, 4096, 1 << 20, 0xFFFF_FFFF, UInt64(Int64.max)],
        tokens: [
            "\"id\":", "\"result\":", "\"error\":", "\"code\":", "\"data\":", "null", "true", "-1", "1e400",
            "18446744073709551616", "\"sha256\":",
        ].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let program = Program.allCases[input.choice(Program.allCases.count)]
        let hello = program == .hello ? reply(&input) : nil
        var replies: [Reply] = []
        while !input.isExhausted { replies.append(reply(&input)) }
        let agent = Agent(hello: hello, replies: replies)
        let host = agent.host
        let done = DispatchSemaphore(value: 0)
        Task {
            await run(program, over: host)
            done.signal()
        }
        done.wait()
        agent.waitForItsEnd()
    }

    static func run(_ program: Program, over host: FileHandle) async {
        let connection: GuestAgentConnection
        do {
            connection = try await GuestAgentClient.connect(over: host, replyTimeout: .seconds(2))
        } catch {
            expectServiceError(error, "hello")
            return
        }
        defer {
            (connection.updater as? GuestAgentChannel)?.close(because: .guestAgentUnavailable("the input ended"))
        }
        guard let agent = connection.agent else { return }
        for call in calls(of: program) {
            do {
                try await call.body(agent)
            } catch {
                expectServiceError(error, call.name)
            }
        }
    }

    static func expectServiceError(_ error: any Error, _ name: String) {
        guard error is ServiceError else { fatalError("agent-replies: \(name) threw \(error)") }
    }

    struct Call: Sendable {
        var name: String
        var body: @Sendable (any GuestAgent) async throws -> Void
    }

    static let process = "00000000000000aa"
    static let tunnel = "00000000000000ab"

    static func calls(of program: Program) -> [Call] {
        switch program {
        case .hello:
            []
        case .info:
            [Call(name: "guest/info") { _ = try await $0.info() }]
        case .files:
            [
                Call(name: "file/read") { _ = try await $0.read("/etc/hostname", offset: 0, length: 4096) },
                Call(name: "file/stat") { _ = try await $0.status(ofFile: "/etc/hostname") },
                Call(name: "file/digest") { _ = try await $0.digest(ofFile: "/etc/hostname") },
            ]
        case .process:
            [
                Call(name: "process/start") {
                    _ = try await $0.startProcess(GuestProcessRequest(["sh", "-c", "echo"]), id: process, again: false)
                },
                Call(name: "process/output") {
                    _ = try await $0.readOutput(.standardOutput, of: process, at: 0, length: 4096, waiting: .zero)
                },
                Call(name: "process/wait") { _ = try await $0.waitForProcess(process, upTo: .zero) },
                Call(name: "process/input") {
                    _ = try await $0.writeInput(Data("y\n".utf8), at: 0, closing: true, to: process, waiting: .zero)
                },
            ]
        case .clipboard:
            [
                Call(name: "clipboard") { agent in
                    let state = try await agent.watchClipboard(after: nil, waiting: .zero)
                    for part in state.fitting().parts {
                        _ = try await agent.readClipboard(part, of: state)
                    }
                }
            ]
        case .tree:
            [
                Call(name: "accessibility/tree") {
                    let tree = try await $0.accessibilityTree(
                        AccessibilityTreeRequest(), epoch: 1, display: (width: 1280, height: 800))
                    // The worker's reads of a checked tree, and comparisons that pair, add, remove and change
                    // (ADR-0142).
                    let interactive = tree.interactive()
                    let skeleton = tree.skeleton(depth: AccessibilityReadLimits.defaultSkeletonDepth)
                    _ = tree.compared(with: interactive, since: "00000000")
                    _ = skeleton.compared(with: tree, since: "00000000")
                }
            ]
        case .tunnel:
            [
                Call(name: "tunnel/open") {
                    _ = try await $0.openTunnel(
                        GuestTunnelRequest(id: tunnel, transport: .tcp, target: .localhost, port: 8080))
                },
                Call(name: "tunnel/read") {
                    _ = try await $0.readTunnel(tunnel, .udp, at: 0, length: 4096, waiting: .zero, room: true)
                },
                Call(name: "tunnel/send") {
                    _ = try await $0.sendTunnel(Data([1, 2, 3]), at: 0, closing: false, to: tunnel)
                },
            ]
        case .shares:
            [
                Call(name: "share/mount") {
                    _ = try await $0.mountShares(generation: "1", names: ["work"], force: false)
                },
                Call(name: "share/replay") {
                    _ = try await $0.replayShareChanges([
                        ShareReplay(path: "/mnt/osmates/work/a", seconds: 1, nanoseconds: 2)
                    ])
                },
            ]
        case .disk:
            [Call(name: "disk/grow") { _ = try await $0.growDisk(to: 64 << 30) }]
        case .network:
            [
                Call(name: "network/check") {
                    _ = try await $0.checkNetwork(
                        ["10.0.2.2:80", "example.com:443"], lookup: true, timeout: .seconds(1))
                }
            ]
        case .controllers:
            [Call(name: "usb/controllers") { _ = try await $0.usbControllers() }]
        case .session:
            [
                Call(name: "session/state") { _ = try await $0.sessionState() },
                Call(name: "login/focus") { _ = try await $0.loginFocus(waiting: .zero) },
            ]
        case .drag:
            [Call(name: "drag/files") { _ = try await $0.takeDraggedFiles(at: DisplayPoint(x: 10, y: 20)) }]
        case .keyboard:
            [Call(name: "keyboard/layout") { _ = try await $0.keyboardLayout() }]
        case .rosetta:
            [
                Call(name: "rosetta/register") { _ = try await $0.registerRosetta(again: false) },
                Call(name: "rosetta/register again") { _ = try await $0.registerRosetta(again: true) },
            ]
        case .host:
            [
                Call(name: "host/next") { _ = try await $0.nextHostCall(waiting: .zero) },
                Call(name: "host/answer") {
                    _ = try await $0.answerHostCall(
                        GuestHostCallID(String(repeating: "0", count: 32))!, GuestHostAnswer(.done, "done"))
                },
            ]
        case .locale:
            [
                Call(name: "locale/get") { _ = try await $0.locale() },
                Call(name: "locale/set") { _ = try await $0.setLocale(FakeHostLocale.london) },
            ]
        case .windows:
            [
                Call(name: "bitlocker/status") { _ = try await $0.bitLocker(.status) },
                Call(name: "bitlocker/suspend") { _ = try await $0.bitLocker(.suspend(reboots: 1)) },
                Call(name: "bitlocker/resume") { _ = try await $0.bitLocker(.resume) },
                Call(name: "device/drivers") { _ = try await $0.deviceDrivers(matching: WindowsGraphicsDriver.gpuID) },
                Call(name: "device/install") {
                    _ = try await $0.installDriver(
                        WindowsGraphicsDriver.current.stagedSetupFile, on: WindowsGraphicsDriver.acceleratedGPUID)
                },
                Call(name: "device/stop") {
                    _ = try await $0.stopDevices(matching: WindowsGraphicsDriver.acceleratedGPUID)
                },
                Call(name: "device/start") {
                    _ = try await $0.startDevices(matching: WindowsGraphicsDriver.acceleratedGPUID)
                },
            ]
        case .desktop:
            [
                Call(name: "windows/watch") { agent in
                    let list = try await agent.watchWindows(after: nil, waiting: .zero)
                    readDesktop(list)
                },
                Call(name: "windows/arrange") { _ = try await $0.arrangeWindows([12345, 67890]) },
                Call(name: "windows/act") { _ = try await $0.act(on: 12345, .focus) },
                Call(name: "windows/act place") {
                    _ = try await $0.act(
                        on: 12345, .place(GuestWindowList.Frame(left: 92, top: 80, right: 1308, bottom: 908)))
                },
                Call(name: "apps/list") { agent in
                    var taken: Set<String> = []
                    for app in try await agent.listApps(after: nil, waiting: .zero).apps {
                        taken.insert(LauncherNaming.fileName(appName: app.name, taken: taken))
                        _ = LauncherNaming.bundleIdentifier(machine: VirtualMachineID(), app: app.id)
                    }
                },
                Call(name: "apps/open") { try await $0.openApp(notepad) },
                Call(name: "apps/icon") { _ = try await $0.icon(ofApp: notepad) },
            ]
        }
    }

    static let notepad = "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"

    // The worker's reads of a checked list, on a display of its own size whatever the guest names (ADR-0249 points 3,
    // 4, 6 and 9).
    static func readDesktop(_ list: GuestWindowList) {
        let shown = SeamlessPolicy.shown(list)
        let outside = list.workArea.map { PixelInsets(outside: list.onDisplay($0), width: 2936, height: 1806) }
        _ = SeamlessLayout.displaySize(visibleWidth: 1470, visibleHeight: 855, scale: 2, outside: outside ?? .zero)
        let layout = SeamlessLayout(
            visibleFrame: MacRect(x: 0, y: 64, width: 1470, height: 855), scale: 2, displayWidth: 2936,
            displayHeight: 1806, workArea: list.workArea.map(list.onDisplay))
        _ = SeamlessPolicy.arrangement(macOrder: shown.map(\.handle).reversed(), list: list)
        for window in shown {
            _ = layout.cut(list.onDisplay(window.outer))
            _ = layout.cut(list.onDisplay(window.frame))
            _ = layout.displayPoint(of: MacPoint(x: layout.macRect(of: list.onDisplay(window.outer)).x, y: 500))
            _ = SeamlessPolicy.corners(window, scale: 2)
            _ = SeamlessPolicy.borders(window)
            _ = SeamlessPolicy.covered(list, at: DisplayPoint(x: 300, y: 300), target: window.handle)
            _ = SeamlessPolicy.keysReach(list, keyWindow: window.handle)
        }
    }

    // MARK: - Seeds, from the replies GuestAgentClient's tests script

    static func message(_ object: [String: Any], _ data: Data = Data()) -> Message {
        do {
            return Message(json: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), data: data)
        } catch {
            fatalError("agent-replies: a seed that is not JSON")
        }
    }

    static func result(_ id: Int, _ result: Any, _ data: Data = Data()) -> Message {
        message(["jsonrpc": "2.0", "id": id, "result": result], data)
    }

    static var hello: Message {
        result(
            1,
            [
                "version": 2,
                "identity": [
                    "version": "0.2.0", "build": String(repeating: "3fa2c1d0", count: 8), "os": "linux",
                    "arch": "aarch64",
                ],
            ])
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func program(_ program: Program, hello: Message? = nil, _ replies: [Message]) -> [UInt8] {
        var bytes = FuzzProgram()
        bytes.choice(program.rawValue, of: Program.allCases.count)
        for message in (hello.map { [$0] } ?? []) + replies {
            bytes.choice(0, of: 4)
            bytes.bytes([UInt8](message.json))
            bytes.bytes([UInt8](message.data))
        }
        return bytes.bytes
    }

    // Notepad's window, its Save dialog and a console of another program above them, as a Windows agent lists them at
    // 200 % with the taskbar along the bottom.
    static func desktopWindows(frame: [String: Int] = ["left": 100, "top": 80, "right": 1300, "bottom": 900])
        -> [String: Any]
    {
        func window(
            _ handle: Int, z: Int, process: Int, image: String, title: String, frame: [String: Int], kind: String,
            ownedBy: Int = 0
        ) -> [String: Any] {
            [
                "handle": handle, "process": process, "image": image,
                "app": image == "Notepad.exe" ? notepad : "{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\cmd.exe",
                "title": title, "titleCut": false, "frame": frame,
                "outer": [
                    "left": frame["left"]! - 8, "top": frame["top"]!, "right": frame["right"]! + 8,
                    "bottom": frame["bottom"]! + 8,
                ],
                "z": z, "dpi": 192, "state": "normal", "ownedBy": ownedBy, "kind": kind, "topmost": false,
                "activates": true, "enabled": handle != 12345, "corners": "round", "elevated": false,
            ]
        }
        return [
            "generation": 7, "woke": "hook",
            "display": ["x": 0, "y": 0, "width": 2944, "height": 1920, "dpi": 192],
            "workArea": ["left": 0, "top": 0, "right": 2944, "bottom": 1824], "foreground": 67890,
            "windows": [
                window(
                    131_330, z: 0, process: 5220, image: "cmd.exe", title: "Command Prompt",
                    frame: ["left": 900, "top": 500, "right": 2100, "bottom": 1300], kind: "main"),
                window(
                    67890, z: 1, process: 4120, image: "Notepad.exe", title: "Save as",
                    frame: ["left": 300, "top": 200, "right": 1100, "bottom": 800], kind: "owned", ownedBy: 12345),
                window(
                    12345, z: 2, process: 4120, image: "Notepad.exe", title: "Untitled - Notepad", frame: frame,
                    kind: "main"),
            ],
        ]
    }

    static func desktopApps() -> [String: Any] {
        [
            "digest": sha256(Data("apps".utf8)),
            "apps": [
                ["id": notepad, "name": "Notepad", "icon": sha256(icon)],
                [
                    "id": "{6D809377-6AF0-444B-8957-A3773F02200E}\\Paint\\paint.exe", "name": "Paint",
                    "icon": sha256(icon),
                ],
            ],
        ]
    }

    static let icon = FakeGuestDesktop.icon().pixels

    static func withoutDisplay(_ tree: [String: Any], boxes: Bool) -> [String: Any] {
        var tree = tree
        tree["display"] = nil
        if !boxes, let elements = tree["elements"] as? [[String: Any]] {
            tree["elements"] = elements.map { element in element.filter { $0.key != "box" } }
        }
        return tree
    }

    static var seeds: [FuzzSeed] {
        let text = Data("hello".utf8)
        let pixels = Data((0..<16).map { UInt8($0 * 16) })
        let tree: [String: Any] = [
            "display": ["width": 2880, "height": 1800], "scope": "focused", "walked": 2, "listed": 2,
            "truncated": NSNull(), "elapsedMs": 63,
            "elements": [
                [
                    "ref": "kqzxw1", "depth": 0, "role": "window", "native": "Window", "name": "Notes",
                    "box": [0, 0, 1440, 900], "states": ["focused"], "actions": ["focus"],
                ],
                [
                    "ref": "kqzxw2", "depth": 1, "role": "button", "native": "Button", "name": "OK",
                    "box": [10, 20, 80, 30], "states": ["focusable"], "actions": ["invoke", "focus"],
                ],
            ],
        ]
        let locale: [String: Any] = [
            "timeZone": "Europe/London", "user": "ana", "languages": ["en-US", "en-GB"], "locale": "en_GB",
            "inputSource": "com.apple.keylayout.Dvorak", "inputSourceKind": "layout",
            "layout": "com.apple.keylayout.Dvorak", "keyboardType": 40, "keyboardKind": "ansi",
        ]
        let keys: [[String: Any]] = [
            ["scan": 0x10, "vk": 0x41, "shift": false, "altgr": false, "text": "a", "dead": false],
            ["scan": 0x0B, "vk": 0x30, "shift": false, "altgr": true, "text": "@", "dead": false],
            ["scan": 0x1A, "vk": 0xDD, "shift": false, "altgr": false, "text": "^", "dead": true],
            ["scan": 0x39, "vk": 0x20, "shift": false, "altgr": false, "text": " ", "dead": false],
        ]
        return [
            FuzzSeed("hello", program(.hello, hello: hello, [])),
            FuzzSeed(
                "desktop",
                program(
                    .desktop,
                    [
                        result(2, desktopWindows()), result(3, ["generation": 8]),
                        result(4, ["done": true, "foreground": 12345]),
                        result(5, ["done": false, "foreground": 12345]),
                        // An icon's 256 KB do not fit an input: the seed's are cut, which ends the connection.
                        result(6, desktopApps()), result(7, [:]),
                        result(8, ["width": 256, "height": 256, "icon": sha256(icon)], icon.prefix(64)),
                    ])),
            FuzzSeed(
                "desktop-inverted",
                program(
                    .desktop,
                    [result(2, desktopWindows(frame: ["left": 900, "top": 100, "right": 100, "bottom": 700]))])),
            FuzzSeed(
                "desktop-locked",
                program(
                    .desktop,
                    [
                        message([
                            "jsonrpc": "2.0", "id": 2,
                            "error": [
                                "code": -32008, "message": "the screen is locked",
                                "data": ["user": "ana", "locked": true],
                            ],
                        ]),
                        message([
                            "jsonrpc": "2.0", "id": 3,
                            "error": ["code": -32007, "message": "windows/arrange is not available here"],
                        ]),
                    ])),
            FuzzSeed(
                "host-next",
                program(
                    .host,
                    [
                        result(
                            2,
                            [
                                "call": [
                                    "id": "0123456789abcdef0123456789abcdef", "action": "revert",
                                    "params": ["snapshot": "before-tests"],
                                    "caller": [
                                        "account": "root", "accountId": "0", "process": ["pid": 4120, "image": "tool"],
                                        "administrator": true,
                                    ],
                                ]
                            ]),
                        result(3, ["delivered": true]),
                    ])),
            FuzzSeed(
                "keyboard-layout",
                program(.keyboard, [result(2, ["layout": "040C040C", "source": "foreground", "keys": keys])])),
            FuzzSeed(
                "rosetta",
                program(
                    .rosetta,
                    [
                        result(2, ["byGuest": false]),
                        message([
                            "jsonrpc": "2.0", "id": 3,
                            "error": ["code": -32007, "message": "the guest turned off its binfmt_misc entry rosetta"],
                        ]),
                    ])),
            FuzzSeed(
                "locale",
                program(
                    .locale,
                    [
                        result(2, locale),
                        result(
                            3, locale.merging(["notSet": ["keyboardLayouts": ["com.apple.keylayout.Dvorak"]]]) { $1 }),
                    ])),
            FuzzSeed(
                "bitlocker",
                program(
                    .windows,
                    [
                        result(2, ["present": true, "conversion": 1, "protection": 1, "tpmProtector": true]),
                        result(3, ["result": "suspended", "reboots": 1]),
                        result(
                            4, ["present": true, "conversion": 1, "protection": 1, "tpmProtector": true]),
                    ])),
            FuzzSeed(
                "device-drivers",
                program(
                    .windows,
                    [
                        result(2, ["present": true, "conversion": 0]),
                        result(3, ["result": "notNeeded", "reason": "notEncrypted"]),
                        result(4, ["present": true, "conversion": 0]),
                        result(
                            5,
                            [
                                "devices": [
                                    [
                                        "instance": "PCI\\VEN_1AF4&DEV_1050&SUBSYS_11011AF4&REV_02\\3&11583659&0&18",
                                        "present": true, "inf": "oem4.inf", "version": "100.6.101.58000",
                                    ],
                                    [
                                        "instance": "PCI\\VEN_1AF4&DEV_1050&SUBSYS_11011AF4&REV_01\\3&11583659&0&18",
                                        "present": false, "inf": "oem0.inf", "version": "100.103.104.30200",
                                    ],
                                ]
                            ]),
                        result(6, ["restart": false]),
                        result(7, ["instances": ["PCI\\VEN_1AF4&DEV_1050&SUBSYS_11011AF4&REV_02\\3&11583659&0&18"]]),
                        result(8, ["instances": []]),
                    ])),
            FuzzSeed(
                "hello-older-version",
                program(
                    .hello,
                    hello: message([
                        "jsonrpc": "2.0", "id": 1,
                        "error": [
                            "code": -32002, "message": "unsupported",
                            "data": [
                                "identity": [
                                    "version": "0.1.0", "build": String(repeating: "0", count: 64), "os": "windows",
                                    "arch": "x86_64",
                                ]
                            ],
                        ],
                    ]), [])),
            FuzzSeed(
                "info",
                program(
                    .info,
                    [
                        result(
                            2,
                            [
                                "hostname": "debian", "operatingSystem": "Debian GNU/Linux 13", "kernel": "6.12.48",
                                "addresses": [["interface": "enp0s1", "address": "192.168.64.5"]],
                                "sharesRoot": "/mnt/osmates", "time": ["seconds": 1_790_000_000, "nanoseconds": 5],
                            ])
                    ])),
            FuzzSeed(
                "info-signed-addresses",
                program(
                    .info,
                    [
                        result(
                            2,
                            [
                                "hostname": "debian", "operatingSystem": "Debian GNU/Linux 13", "kernel": "6.12.48",
                                "addresses": [
                                    ["interface": "enp0s1", "address": "+192.168.64.5"],
                                    ["interface": "enp0s1", "address": "192.168.64.-0"],
                                ],
                                "sharesRoot": "/mnt/osmates", "time": ["seconds": 1_790_000_000, "nanoseconds": 5],
                            ])
                    ])),
            FuzzSeed(
                "files",
                program(
                    .files,
                    [
                        result(2, ["eof": true], Data("debian\n".utf8)), result(3, ["kind": "file", "size": 7]),
                        result(4, ["size": 7, "sha256": sha256(Data("debian\n".utf8))]),
                    ])),
            FuzzSeed(
                "process",
                program(
                    .process,
                    [
                        result(2, ["process": process, "pid": 4242]),
                        result(3, ["offset": 0, "end": true], Data("hello\n".utf8)),
                        result(4, ["running": false, "exitCode": 0, "signal": NSNull(), "timedOut": false]),
                        message(["jsonrpc": "2.0", "id": 5, "error": ["code": -32006, "message": "input closed"]]),
                    ])),
            FuzzSeed(
                "clipboard",
                program(
                    .clipboard,
                    [
                        result(
                            2,
                            [
                                "sequence": 7, "origin": "guest", "concealed": false, "user": "ana", "folder": "/tmp/x",
                                "text": ["bytes": text.count, "sha256": sha256(text)],
                                "image": ["width": 2, "height": 2, "sha256": sha256(pixels)],
                            ]),
                        result(3, ["total": text.count, "sha256": sha256(text)], text),
                        result(4, ["total": pixels.count, "sha256": sha256(pixels)], pixels),
                    ])),
            FuzzSeed("tree", program(.tree, [result(2, tree)])),
            // A Wayland desktop's tree, which has no display; with a box it breaks the protocol (ADR-0146).
            FuzzSeed("tree-without-display", program(.tree, [result(2, withoutDisplay(tree, boxes: false))])),
            FuzzSeed("tree-without-display-with-box", program(.tree, [result(2, withoutDisplay(tree, boxes: true))])),
            FuzzSeed(
                "tunnel",
                program(
                    .tunnel,
                    [
                        result(2, ["tunnel": tunnel, "address": "127.0.0.1"]),
                        result(
                            3, ["offset": 0, "taken": 0, "room": 262_144, "end": NSNull(), "dropped": 1],
                            Data([0, 3, 7, 8, 9])),
                        result(4, ["taken": 3, "room": 1000]),
                    ])),
            FuzzSeed(
                "shares",
                program(
                    .shares,
                    [
                        result(2, ["root": "/mnt/osmates", "mounted": true, "remounted": false]),
                        result(
                            3,
                            ["replayed": 0, "unchanged": 0, "failed": [["path": "a", "error": "gone"]], "fresh": true]),
                    ])),
            FuzzSeed(
                "disk",
                program(
                    .disk,
                    [
                        result(
                            2,
                            [
                                "result": "grown", "diskSize": 64 << 30, "volume": "/", "partitionSize": 63 << 30,
                                "volumeSize": 62 << 30, "volumeFree": 40 << 30, "spaceAfter": 0,
                                "recovery": ["size": 1 << 30, "enabled": true],
                            ])
                    ])),
            FuzzSeed(
                "network",
                program(
                    .network,
                    [
                        result(
                            2,
                            [
                                "results": [
                                    ["target": "10.0.2.2:80", "outcome": "connected"],
                                    ["target": "example.com:443", "outcome": "timedOut", "error": "no answer"],
                                ],
                                "lookups": [["server": "10.0.2.3", "outcome": "failed", "rcode": 2]],
                            ])
                    ])),
            FuzzSeed(
                "controllers",
                program(
                    .controllers, [result(2, ["controllers": [["address": "0000:00:01.0", "driver": "xhci_hcd"]]])])),
            FuzzSeed(
                "session",
                program(
                    .session,
                    [
                        result(
                            2,
                            [
                                "graphical": true, "user": "ana", "loginScreen": false, "locked": false,
                                "dialogs": ["uac"], "utcOffset": 25200, "accessibility": "allowed",
                            ])
                    ])),
            FuzzSeed(
                "drag",
                program(
                    .drag,
                    [result(2, ["files": [["path": #"C:\Users\ana\a.txt"#, "folder": false, "count": 1, "bytes": 5]]])])
            ),
        ]
    }
}
