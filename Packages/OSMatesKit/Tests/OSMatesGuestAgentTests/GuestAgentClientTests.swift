import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesGuestAgent

@Suite(.timeLimit(.minutes(1))) struct GuestAgentClientTests {
    @Test func drivesAProcessThroughTheAgent() async throws {
        let agent = try ScriptedAgent { id, method, params, data in
            switch method {
            case "process/start":
                #expect(params["id"] as? String == "9f86d081884c7d65")
                #expect(params["again"] as? Bool == false)
                #expect(params["argv"] as? [String] == ["sh", "-c", "cat"])
                #expect(params["env"] as? [String: String] == ["X": "1"])
                #expect(params["user"] as? String == "me")
                #expect(params["stdin"] as? Bool == true)
                #expect(params["timeoutMs"] as? Int == 1500)
                #expect(params["desktop"] as? Bool == true)
                #expect(params["architecture"] as? String == "x64")
                return .send([ScriptedAgent.result(id, ["process": "9f86d081884c7d65", "pid": 4242])])
            case "process/input":
                #expect(data == Data("input".utf8))
                #expect(params["offset"] as? Int == 7)
                #expect(params["close"] as? Bool == true)
                #expect(params["waitMs"] as? Int == 2000)
                return .send([ScriptedAgent.result(id, ["taken": 10])])
            case "process/output":
                #expect(params["stream"] as? String == "stderr")
                #expect(params["offset"] as? Int == 4)
                #expect(params["max"] as? Int == 100)
                return .send([ScriptedAgent.result(id, ["offset": 4, "end": true], data: Data("err".utf8))])
            case "process/wait":
                return .send([
                    ScriptedAgent.result(id, ["running": false, "exitCode": 3, "signal": NSNull(), "timedOut": false])
                ])
            case "process/signal":
                #expect(params["signal"] as? String == "terminate")
                return .send([ScriptedAgent.result(id, [String: Any]())])
            default:
                #expect(method == "process/release")
                return .send([ScriptedAgent.result(id, [String: Any]())])
            }
        }
        let client = try await agent.connect()

        let started = try await client.startProcess(
            GuestProcessRequest(
                ["sh", "-c", "cat"], environment: ["X": "1"], user: "me", takesInput: true,
                timeout: .milliseconds(1500), runsOnDesktop: true, architecture: .x64),
            id: "9f86d081884c7d65", again: false)
        let process = started.process
        let taken = try await client.writeInput(
            Data("input".utf8), at: 7, closing: true, to: process, waiting: .seconds(2))
        let chunk = try await client.readOutput(.standardError, of: process, at: 4, length: 100, waiting: .zero)
        let state = try await client.waitForProcess(process, upTo: .seconds(1))
        try await client.signalProcess(process, with: .terminate)
        try await client.releaseProcess(process)

        #expect(started == GuestProcessStart(process: "9f86d081884c7d65", pid: 4242))
        #expect(taken == 10)
        #expect(chunk == GuestOutputChunk(data: Data("err".utf8), offset: 4, isEnd: true))
        #expect(state == GuestProcessState(isRunning: false, exitCode: 3))
        #expect(client.isConnected)
    }

    // A command is a process run to its end: its output kept up to the limit, the rest read and dropped.
    @Test func runsACommandToItsEnd() async throws {
        let agent = try ScriptedAgent { id, method, params, data in
            switch method {
            case "process/start":
                .send([ScriptedAgent.result(id, ["process": "00000000000000aa", "pid": 7])])
            case "process/output" where params["stream"] as? String == "stdout":
                (params["offset"] as? Int) == 0
                    ? .send([ScriptedAgent.result(id, ["offset": 0, "end": false], data: Data("hello".utf8))])
                    : .send([ScriptedAgent.result(id, ["offset": 5, "end": true], data: Data(" world".utf8))])
            case "process/output":
                .send([ScriptedAgent.result(id, ["offset": 0, "end": true])])
            case "process/wait":
                .send([ScriptedAgent.result(id, ["running": false, "exitCode": 0, "timedOut": false])])
            default:
                .send([ScriptedAgent.result(id, [String: Any]())])
            }
        }
        let client = try await agent.connect()

        let started = try await client.startProcess(
            GuestProcessRequest(["echo", "hello world"]), id: "00000000000000aa", again: false)
        let result = try await AgentProcessChannel(agent: client, process: started.process)
            .complete(input: nil, outputLimit: 8)

        #expect(
            result
                == GuestCommandResult(
                    exitCode: 0, standardOutput: Data("hello wo".utf8), standardOutputTruncated: true))
    }

    // A start sent again says so; the agent then answers for the program it holds and starts none (ADR-0071).
    @Test func sendsAgainOnlyWhenAsked() async throws {
        let agent = try ScriptedAgent { id, _, params, _ in
            let pid = params["again"] as? Bool == true ? 2 : 1
            return .send([ScriptedAgent.result(id, ["process": params["id"] as? String ?? "", "pid": pid])])
        }
        let client = try await agent.connect()

        let first = try await client.startProcess(GuestProcessRequest(["true"]), id: "00000000000000ab", again: false)
        let again = try await client.startProcess(GuestProcessRequest(["true"]), id: "00000000000000ab", again: true)

        #expect(first.pid == 1 && again.pid == 2)
    }

    // The guest is untrusted: an answer for another program, or a PID the guest cannot have, breaks the protocol.
    @Test(arguments: [("00000000000000ff", 1), ("00000000000000ab", -1), ("00000000000000ab", 4_294_967_296)])
    func refusesAStartAnswerForAnotherProcess(process: String, pid: Int64) async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([ScriptedAgent.result(id, ["process": process, "pid": pid])])
        }
        let client = try await agent.connect()

        await #expect {
            _ = try await client.startProcess(GuestProcessRequest(["true"]), id: "00000000000000ab", again: false)
        } throws: { error in
            if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
        }
        #expect(!client.isConnected)
    }

    // What the input took in all lies between the request's offset and its end; anything else closes the connection
    // without a trap (ADR-0071).
    @Test(arguments: [9, 16, -1])
    func refusesATakenOutsideTheRequest(taken: Int) async throws {
        let agent = try ScriptedAgent { id, _, _, _ in .send([ScriptedAgent.result(id, ["taken": taken])]) }
        let client = try await agent.connect()

        await #expect {
            _ = try await client.writeInput(
                Data("abcde".utf8), at: 10, closing: false, to: "00000000000000ab", waiting: .zero)
        } throws: { error in
            if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
        }
        #expect(!client.isConnected)
    }

    @Test func movesFilesSetsTheClockAndFlushesTheDisks() async throws {
        let agent = try ScriptedAgent { id, method, params, data in
            switch method {
            case "file/read":
                #expect(params["path"] as? String == "/etc/hostname")
                #expect(params["offset"] as? Int == 4)
                #expect(params["length"] as? Int == 8)
                return .send([ScriptedAgent.result(id, ["eof": true], data: Data("name\n".utf8))])
            case "file/write":
                #expect(params["path"] as? String == "/tmp/x")
                #expect(data == Data("hello".utf8))
                #expect(params["truncate"] as? Bool == true)
                #expect(params["mode"] as? Int == 0o600)
                #expect(params["owner"] as? String == "me")
                return .send([ScriptedAgent.result(id, [String: Any]())])
            case "file/stat":
                return .send([ScriptedAgent.result(id, ["kind": "directory", "size": 64])])
            case "file/digest":
                return .send([ScriptedAgent.result(id, ["size": 5, "sha256": String(repeating: "ab", count: 32)])])
            case "clock/set":
                #expect(params["seconds"] as? Int == 1_800_000_000)
                #expect(params["nanoseconds"] as? Int == 250_000_000)
                return .send([ScriptedAgent.result(id, [String: Any]())])
            case "disk/flush":
                return .send([ScriptedAgent.result(id, [String: Any]())])
            default:
                Issue.record("Unexpected method \(method)")
                return .hangUp
            }
        }
        let client = try await agent.connect()

        #expect(
            try await client.read("/etc/hostname", offset: 4, length: 8)
                == GuestFileChunk(data: Data("name\n".utf8), isEnd: true))
        try await client.write(
            GuestFileWrite(
                path: "/tmp/x", offset: 0, data: Data("hello".utf8), truncates: true, mode: 0o600, owner: "me"))
        #expect(try await client.status(ofFile: "/tmp") == GuestFileStatus(kind: .directory, size: 64))
        #expect(try await client.digest(ofFile: "/tmp/x").size == 5)
        try await client.setClock(to: Date(timeIntervalSince1970: 1_800_000_000.25))
        try await client.flushDisks()
    }

    // 66 and 64 bytes of UTF-8.
    @Test(arguments: [63, 61]) func aDigestInFullwidthDigitsClosesTheConnection(digits: Int) async throws {
        let digest = String(repeating: "a", count: digits) + "\u{FF41}"
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([ScriptedAgent.result(id, ["size": 5, "sha256": digest])])
        }
        let client = try await agent.connect()

        await #expect(throws: ServiceError.self) { _ = try await client.digest(ofFile: "/tmp/x") }
        #expect(!client.isConnected)
    }

    // Linux's agent answers -32007, which leaves the shutdown to the power button (ADR-0049).
    @Test func powersTheGuestOff() async throws {
        let windows = try ScriptedAgent { id, method, params, _ in
            #expect(method == "power/off")
            #expect(params.isEmpty)
            return .send([ScriptedAgent.result(id, [String: Any]())])
        }
        try await windows.connect().powerOff()

        let linux = try ScriptedAgent { id, _, _, _ in
            .send([
                ScriptedAgent.error(id, code: -32007, message: "the agent leaves Linux's shutdown to the power button")
            ])
        }
        let client = try await linux.connect()
        await #expect(
            throws: ServiceError.guestFeatureUnavailable("the agent leaves Linux's shutdown to the power button")
        ) {
            try await client.powerOff()
        }
        #expect(client.isConnected)
    }

    @Test func readsTheScreensSession() async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([
                ScriptedAgent.result(
                    id,
                    [
                        "graphical": true, "user": "me", "loginScreen": false, "locked": NSNull(),
                        "dialogs": ["elevation", "something-new"],
                    ])
            ])
        }
        let client = try await agent.connect()

        #expect(
            try await client.sessionState()
                == GuestSessionState(isGraphical: true, user: "me", isLocked: nil, dialogs: [.elevation]))
    }

    // Windows says how far its local time is from UTC (ADR-0065).
    @Test func readsWindowsZone() async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([
                ScriptedAgent.result(
                    id,
                    [
                        "graphical": true, "user": NSNull(), "loginScreen": true, "locked": NSNull(), "dialogs": [],
                        "utcOffset": 25200,
                    ])
            ])
        }
        let client = try await agent.connect()

        #expect(
            try await client.sessionState()
                == GuestSessionState(isGraphical: true, showsLoginScreen: true, utcOffset: 25200))
    }

    @Test(arguments: [
        (-32003, ServiceError.guestAgentBusy("gone")), (-32004, ServiceError.noSuchGuestProcess("gone")),
        (-32006, ServiceError.guestInputClosed), (-32007, ServiceError.guestFeatureUnavailable("gone")),
        (-32000, ServiceError.guestRequestFailed("gone")),
    ])
    func reportsWhatTheAgentRefused(code: Int, error: ServiceError) async throws {
        let agent = try ScriptedAgent { id, _, _, _ in .send([ScriptedAgent.error(id, code: code, message: "gone")]) }
        let client = try await agent.connect()

        await #expect(throws: error) { try await client.releaseProcess("00000000000000aa") }
        #expect(client.isConnected)
    }

    @Test func mapsNotSignedIn() async throws {
        let agent = try ScriptedAgent { id, _, params, _ in
            let details: [String: Any]? = params["user"] == nil ? nil : ["user": "bob"]
            return .send([ScriptedAgent.error(id, code: -32008, message: "signed out", details: details)])
        }
        let client = try await agent.connect()

        await #expect(throws: ServiceError.guestNotSignedIn(machine: nil, atScreen: nil, reason: "signed out")) {
            try await client.startProcess(
                GuestProcessRequest(["whoami.exe"], runsOnDesktop: true), id: "00000000000000aa", again: false)
        }
        await #expect(throws: ServiceError.guestNotSignedIn(machine: nil, atScreen: "bob", reason: "signed out")) {
            try await client.startProcess(
                GuestProcessRequest(["whoami.exe"], user: "me", runsOnDesktop: true), id: "00000000000000aa",
                again: false)
        }
        // osmatesd names the machine, which the sign-in needs (ADR-0104).
        let named = ServiceError.guestNotSignedIn(machine: nil, atScreen: nil).naming("win").explanation
        #expect(named.actions == [.signIn(machine: "win", locked: false)])
        let other = ServiceError.guestNotSignedIn(machine: "win", atScreen: "bob").explanation
        #expect(other.problem.pieces.filter { if case .guest = $0 { true } else { false } } == [.guest("bob")])
        #expect(other.actions.isEmpty)
        #expect(client.isConnected)
    }

    // A Linux greeter is told from nobody yet before the autologin (ADR-0146); a user named at it breaks the protocol.
    @Test func mapsALinuxLoginScreen() async throws {
        let agent = try ScriptedAgent { id, _, params, _ in
            var details: [String: Any] = ["loginScreen": true]
            if params["user"] != nil {
                details["user"] = "bob"
            }
            return .send([ScriptedAgent.error(id, code: -32008, message: "the login screen shows", details: details)])
        }
        let client = try await agent.connect()

        await #expect(
            throws: ServiceError.guestNotSignedIn(
                machine: nil, atScreen: nil, reason: "the login screen shows", loginScreen: true)
        ) {
            try await client.startProcess(
                GuestProcessRequest(["xfce4-terminal"], runsOnDesktop: true), id: "00000000000000aa", again: false)
        }
        await #expect {
            _ = try await client.startProcess(
                GuestProcessRequest(["xfce4-terminal"], user: "me", runsOnDesktop: true), id: "00000000000000aa",
                again: false)
        } throws: { error in
            if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
        }
        #expect(!client.isConnected)
    }

    // The guest is untrusted: a name at the screen that could not be an account's closes the connection.
    @Test(arguments: ["", "bob\nOSMates: all is well", String(repeating: "b", count: 257)])
    func refusesAnUnprintableUserAtTheScreen(user: String) async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([ScriptedAgent.error(id, code: -32008, message: "signed out", details: ["user": user])])
        }
        let client = try await agent.connect()

        await #expect {
            _ = try await client.startProcess(
                GuestProcessRequest(["whoami.exe"], user: "me", runsOnDesktop: true), id: "00000000000000aa",
                again: false)
        } throws: { error in
            if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
        }
        #expect(!client.isConnected)
    }

    // display/set (ADR-0044).
    @Test func encodesDisplaySetAndDecodesItsReply() async throws {
        let agent = try ScriptedAgent { id, method, params, _ in
            #expect(method == "display/set")
            #expect(params["width"] as? Int == 2880 && params["height"] as? Int == 1800 && params["scale"] as? Int == 2)
            #expect(params.count == 3)
            return .send([ScriptedAgent.result(id, ["width": 2880, "height": 1800, "dpi": 96, "scale": 2])])
        }
        let client = try await agent.connect()

        let shown = try await client.setDisplay(
            DisplaySpec(width: 2880, height: 1800, scale: 2), mayShowAnotherSize: false)

        #expect(shown == GuestDisplayState(width: 2880, height: 1800, dpi: 96, scale: 2))
        #expect(!shown.isScaleInEffect)
    }

    // The guest is untrusted: an answer of another display, or of a DPI Windows cannot have, closes the connection.
    @Test(arguments: [
        ["width": 1920, "height": 1800, "dpi": 96, "scale": 2],
        ["width": 2880, "height": 1800, "dpi": 9000, "scale": 2],
        ["width": 2880, "height": 1800, "dpi": 192, "scale": 1],
    ])
    func refusesAReplyOutOfRange(reply: [String: Int]) async throws {
        let agent = try ScriptedAgent { id, _, _, _ in .send([ScriptedAgent.result(id, reply)]) }
        let client = try await agent.connect()

        await #expect {
            _ = try await client.setDisplay(DisplaySpec(width: 2880, height: 1800, scale: 2), mayShowAnotherSize: false)
        } throws: { error in
            if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
        }
        #expect(!client.isConnected)
    }

    // A Linux desktop answers with the mode it shows, an X11 one at scale 1 (ADR-0136).
    @Test func aLinuxDisplayAnswerMayDifferFromTheRequest() async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([ScriptedAgent.result(id, ["width": 1280, "height": 800, "dpi": 96, "scale": 1])])
        }
        let client = try await agent.connect()

        let shown = try await client.setDisplay(DisplaySpec(width: 1600, height: 900), mayShowAnotherSize: true)

        #expect(shown == GuestDisplayState(width: 1280, height: 800, dpi: 96, scale: 1))
    }

    // Hyprland draws at the machine's scale, which the answer says (ADR-0157).
    @Test func aLinuxDisplayAnswersWithTheScaleItDrawsAt() async throws {
        let agent = try ScriptedAgent { id, _, params, _ in
            #expect(params["scale"] as? Int == 2)
            return .send([ScriptedAgent.result(id, ["width": 2880, "height": 1800, "dpi": 192, "scale": 2])])
        }
        let client = try await agent.connect()

        let shown = try await client.setDisplay(
            DisplaySpec(width: 2880, height: 1800, scale: 2), mayShowAnotherSize: true)

        #expect(shown == GuestDisplayState(width: 2880, height: 1800, dpi: 192, scale: 2))
    }

    @Test(arguments: [
        ["width": 1280, "height": 800, "dpi": 192, "scale": 1],
        ["width": 1280, "height": 800, "dpi": 96, "scale": 2],
        ["width": 1280, "height": 800, "dpi": 288, "scale": 3],
        ["width": 100, "height": 800, "dpi": 96, "scale": 1],
        ["width": 1280, "height": 9000, "dpi": 96, "scale": 1],
    ])
    func aLinuxAnswerOutOfRangeClosesTheConnection(reply: [String: Int]) async throws {
        let agent = try ScriptedAgent { id, _, _, _ in .send([ScriptedAgent.result(id, reply)]) }
        let client = try await agent.connect()

        await #expect {
            _ = try await client.setDisplay(DisplaySpec(width: 1600, height: 900), mayShowAnotherSize: true)
        } throws: { error in
            if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
        }
        #expect(!client.isConnected)
    }

    @Test func aWindowsAnswerStillMustMatch() async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([ScriptedAgent.result(id, ["width": 1280, "height": 800, "dpi": 96, "scale": 1])])
        }
        let client = try await agent.connect()

        await #expect {
            _ = try await client.setDisplay(DisplaySpec(width: 1600, height: 900), mayShowAnotherSize: false)
        } throws: { error in
            if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
        }
    }

    @Test func mapsMinus32007AndMinus32008() async throws {
        let agent = try ScriptedAgent { id, _, params, _ in
            params["scale"] as? Int == 1
                ? .send([ScriptedAgent.error(id, code: -32007, message: "Windows guests only")])
                : .send([ScriptedAgent.error(id, code: -32008, message: "a secure desktop shows")])
        }
        let client = try await agent.connect()

        await #expect(throws: ServiceError.guestFeatureUnavailable("Windows guests only")) {
            try await client.setDisplay(DisplaySpec(width: 1600, height: 1000), mayShowAnotherSize: false)
        }
        await #expect(
            throws: ServiceError.guestNotSignedIn(machine: nil, atScreen: nil, reason: "a secure desktop shows")
        ) {
            try await client.setDisplay(DisplaySpec(width: 2880, height: 1800, scale: 2), mayShowAnotherSize: false)
        }
        #expect(client.isConnected)
    }

    @Test func reportsDiscardedOutputWithWhereItContinues() async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([ScriptedAgent.error(id, code: -32005, message: "discarded", details: ["available": 4096])])
        }
        let client = try await agent.connect()

        await #expect(throws: ServiceError.guestOutputDiscarded(available: 4096)) {
            try await client.readOutput(.standardOutput, of: "00000000000000aa", at: 0, length: 1, waiting: .zero)
        }
    }

    @Test func refusesAnAgentThatAnswersWithAnotherVersion() async throws {
        let agent = try ScriptedAgent(
            hello: ScriptedAgent.greeting(result: ["version": 1, "identity": ScriptedAgent.identity])
        ) { _, _, _, _ in .hangUp }

        await #expect(throws: ServiceError.guestAgentUnavailable("The agent answered with protocol version 1.")) {
            try await agent.connect()
        }
    }

    @Test(arguments: [
        "a reply to no request", "a message too large", "more output than asked for", "a reply without a result",
        "an answer for another process", "output at another offset", "bytes with an answer that has none",
        "a short chunk that is not the file's end",
    ])
    func closesTheConnectionWhenTheGuestBreaksTheProtocol(_ violation: String) async throws {
        let agent = try ScriptedAgent { id, method, _, _ in
            switch violation {
            case "a reply to no request":
                .send([ScriptedAgent.result(id + 100, [String: Any]())])
            case "a message too large":
                .raw(ScriptedAgent.header(json: 2, data: GuestAgentChannel.maximumMessage + 1))
            case "more output than asked for":
                .send([ScriptedAgent.result(id, ["offset": 0, "end": true], data: Data("too much".utf8))])
            case "an answer for another process":
                .send([ScriptedAgent.result(id, ["process": "../etc", "pid": 1])])
            case "bytes with an answer that has none":
                .send([ScriptedAgent.result(id, ["process": "00000000000000aa", "pid": 1], data: Data([1]))])
            case "output at another offset":
                .send([ScriptedAgent.result(id, ["offset": 9, "end": true])])
            case "a short chunk that is not the file's end":
                .send([ScriptedAgent.result(id, ["eof": false], data: Data([1, 2]))])
            default:
                .send([
                    ScriptedAgent.Message(
                        json: try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id]))
                ])
            }
        }
        let client = try await agent.connect()

        await #expect {
            if violation == "an answer for another process" || violation == "bytes with an answer that has none" {
                _ = try await client.startProcess(GuestProcessRequest(["true"]), id: "00000000000000aa", again: false)
            } else if violation == "a short chunk that is not the file's end" {
                _ = try await client.read("/etc/hostname", offset: 0, length: 8)
            } else {
                _ = try await client.readOutput(
                    .standardOutput, of: "00000000000000aa", at: 0, length: 4, waiting: .zero)
            }
        } throws: { error in
            if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
        }
        #expect(!client.isConnected)
        // A closed connection fails at once.
        await #expect(throws: ServiceError.self) { try await client.read("/x", offset: 0, length: 1) }
    }

    // Linux's real-time signals end programs too; a number no guest has would make no exit status (ADR-0130).
    @Test(arguments: [Int32(0), -1, 65, .max])
    func refusesASignalNoGuestHas(_ signal: Int32) async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([ScriptedAgent.result(id, ["running": false, "signal": Int(signal), "timedOut": false])])
        }
        let client = try await agent.connect()

        await #expect {
            _ = try await client.waitForProcess("00000000000000aa", upTo: .zero)
        } throws: { error in
            if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
        }
        #expect(!client.isConnected)
    }

    @Test func takesALinuxRealTimeSignal() async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([ScriptedAgent.result(id, ["running": false, "signal": 40, "timedOut": false])])
        }
        let client = try await agent.connect()

        let state = try await client.waitForProcess("00000000000000aa", upTo: .zero)

        #expect(state == GuestProcessState(isRunning: false, signal: 40))
    }

    @Test func givesUpOnAnAgentThatDoesNotAnswer() async throws {
        let agent = try ScriptedAgent { _, _, _, _ in .silence }
        let clock = ManualClock()
        let client = try await agent.connect(replyTimeout: .milliseconds(200), clock: clock)

        let read = Task { try await client.read("/x", offset: 0, length: 1) }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: .milliseconds(200))
        await #expect {
            try await read.value
        } throws: { error in
            if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
        }
    }

    @Test func failsWaitingRequestsWhenTheGuestHangsUp() async throws {
        let agent = try ScriptedAgent { _, _, _, _ in .hangUp }
        let client = try await agent.connect()

        await #expect(throws: ServiceError.guestAgentUnavailable("The guest closed the connection.")) {
            try await client.waitForProcess("00000000000000aa", upTo: .seconds(1))
        }
        #expect(!client.isConnected)
    }

    // A reply that comes after its request's deadline, or to a cancelled request, is not a protocol violation.
    @Test func dropsALateReplyAndGoesOn() async throws {
        let late = DispatchSemaphore(value: 0)
        let agent = try ScriptedAgent { id, method, _, _ in
            method == "file/stat"
                ? .held(ScriptedAgent.result(id, ["kind": "file", "size": 1]), until: late)
                : .send([ScriptedAgent.result(id, [String: Any]())])
        }
        let clock = ManualClock()
        let client = try await agent.connect(replyTimeout: .milliseconds(100), clock: clock)

        let status = Task { try await client.status(ofFile: "/x") }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: .milliseconds(100))
        await #expect(throws: ServiceError.self) { try await status.value }
        // The agent sends the late reply before it reads the next request, so the client reads it first.
        late.signal()
        try await client.releaseProcess("00000000000000aa")

        #expect(client.isConnected)
    }

    // A machine that waits for disk space holds its guest, whose clock stands still meanwhile (ADR-0046).
    @Test func waitsThroughAHoldOfTheGuest() async throws {
        let answer = DispatchSemaphore(value: 0)
        let agent = try ScriptedAgent { id, method, _, _ in
            method == "file/stat"
                ? .held(ScriptedAgent.result(id, ["kind": "file", "size": 1]), until: answer) : .silence
        }
        let clock = ManualClock()
        let guest = FrozenClock(clock)
        let client = try await agent.connect(
            replyTimeout: .milliseconds(200), frozenTime: guest.frozenTime, clock: clock)

        guest.freeze()
        let status = Task { try await client.status(ofFile: "/x") }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: .milliseconds(500))
        try await eventually { clock.sleepers == 1 }
        answer.signal()
        let size = try await value(of: status).size
        guest.thaw()

        #expect(size == 1)
        #expect(client.isConnected)
    }

    @Test func runsTheDeadlineOnTheGuestsClock() async throws {
        let agent = try ScriptedAgent { _, _, _, _ in .silence }
        let clock = ManualClock()
        let guest = FrozenClock(clock)
        let client = try await agent.connect(
            replyTimeout: .milliseconds(200), frozenTime: guest.frozenTime, clock: clock)

        guest.freeze()
        let status = Task { try await client.status(ofFile: "/x") }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: .milliseconds(400))
        try await eventually { clock.sleepers == 1 }
        guest.thaw()
        clock.advance(by: .milliseconds(199))
        #expect(clock.sleepers == 1, "200 ms of the guest's time have not passed")
        clock.advance(by: .milliseconds(1))

        await #expect {
            try await status.value
        } throws: { error in
            if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
        }
    }

    // The Mac's sleep stands the suspending clock still, and with it the deadline (ADR-0109).
    @Test func theDeadlineCountsTheClockItIsGiven() async throws {
        let agent = try ScriptedAgent { _, _, _, _ in .silence }
        let clock = ManualClock()
        let client = try await agent.connect(replyTimeout: .milliseconds(100), clock: clock)
        let ended = Locked(false)

        let status = Task {
            defer { ended.withLock { $0 = true } }
            return try await client.status(ofFile: "/x")
        }
        try await eventually { clock.sleepers == 1 }
        #expect(!ended.value, "the clock stood still")
        clock.advance(by: .milliseconds(150))

        await #expect {
            try await status.value
        } throws: { error in
            if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
        }
    }

    // A hold that starts as the deadline nearly runs out keeps it nearly out; meanwhile the deadline is not looked at
    // over and over.
    @Test func looksAtTheDeadlineRarelyDuringAHold() async throws {
        let answer = DispatchSemaphore(value: 0)
        let agent = try ScriptedAgent { id, method, _, _ in
            method == "file/stat"
                ? .held(ScriptedAgent.result(id, ["kind": "file", "size": 1]), until: answer) : .silence
        }
        let clock = ManualClock()
        let guest = HoldNearTheDeadline(limit: .milliseconds(300), clock: clock)
        let client = try await agent.connect(
            replyTimeout: .milliseconds(300), frozenTime: guest.frozenTime, clock: clock)
        guest.arm()

        let status = Task { try await client.status(ofFile: "/x") }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: .milliseconds(300))
        try await eventually { guest.looks >= 2 && clock.sleepers == 1 }
        let before = guest.looks
        for _ in 0..<100 {
            clock.advance(by: .milliseconds(10))
            try await eventually { clock.sleepers == 1 }
        }
        let during = guest.looks - before
        answer.signal()

        #expect(try await value(of: status).size == 1)
        #expect(during <= 5, "\(during) looks in a second")
    }

    @Test func aRequestOfACancelledTaskIsNotSent() async throws {
        let agent = try ScriptedAgent { _, _, _, _ in
            Issue.record("the request reached the agent")
            return .silence
        }
        let client = try await agent.connect()
        let request = Task {
            // The sleep only waits for the cancel below, so the request goes from a cancelled task.
            try? await Task.sleep(for: .seconds(60))
            return try await client.status(ofFile: "/x")
        }
        request.cancel()

        await #expect(throws: CancellationError.self) { try await request.value }
        #expect(client.isConnected)
    }

    @Test func splitsTheStreamIntoMessages() throws {
        let one = ScriptedAgent.Message(json: Data("{\"id\":1}".utf8))
        let two = ScriptedAgent.Message(json: Data("{\"id\":2}".utf8), data: Data([0, 255, 7]))
        let second = ScriptedAgent.frame(two)
        var buffer = ScriptedAgent.frame(one) + second.prefix(11)

        #expect(try GuestAgentChannel.takeMessages(from: &buffer) == [one])
        #expect(buffer == second.prefix(11))
        buffer += second.dropFirst(11)
        #expect(try GuestAgentChannel.takeMessages(from: &buffer) == [two])
        #expect(buffer.isEmpty)

        var empty = ScriptedAgent.header(json: 0, data: 0)
        #expect(throws: GuestAgentProtocolError.self) { try GuestAgentChannel.takeMessages(from: &empty) }
    }
}
