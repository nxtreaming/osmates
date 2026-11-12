import Foundation
import JavaScriptCore
import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesPlatform
import OSMatesTesting
import Testing

@testable import OSMatesRemote

// A signed-in page's machine commands and keys, as a paired Mac's window asks for them (ADR-0174).
@Suite(.timeLimit(.minutes(1))) struct WebControlTests {
    typealias Browser = TailnetWebTests.Browser

    let helper = FakePasskeyHelper(machines: [
        RemoteMachine(
            id: VirtualMachineID(), name: "win", state: .running, system: .windows,
            control: ControlSummary(holder: "“claude” by Anthropic", name: "claude", isPaused: false),
            engine: .hypervisor),
        RemoteMachine(id: VirtualMachineID(), name: "dev", state: .stopped, system: .linux, engine: .virtualization),
    ])
    let sessions = WebSessions()
    let passkey = TailnetWebTests.Authenticator().passkey

    func signedIn(answerWait: Duration = .seconds(10)) async -> Browser {
        await sessions.follow([passkey])
        var browser = Browser(
            endpoint: WebEndpoint(
                site: TailnetWebTests.site, macName: "Studio", requests: helper, service: helper, sessions: sessions,
                signer: nil, answerWait: answerWait))
        browser.cookie = await sessions.open(passkey.id)
        return browser
    }

    @Test func eachCommandReachesOsmatesdAsTheSessionsPasskey() async throws {
        var browser = await signedIn()
        let device = passkey.id
        let controlled = try await browser.send("POST", "/v1/web/control", ["machine": "win", "change": "pause"])
        #expect(controlled.0.status == 200 && controlled.1["controlled"] as? String == "pause")
        _ = try await browser.send("POST", "/v1/web/control", ["machine": "win", "change": "resume"])
        _ = try await browser.send("POST", "/v1/web/control", ["machine": "win", "change": "end"])
        #expect(helper.controls.map(\.0) == [.pause, .resume, .end])
        #expect(helper.controls.allSatisfy { $0.1 == "win" && $0.2 == device })

        let signIn = try await browser.send("POST", "/v1/web/sign-in", ["machine": "win", "assumingLocked": true])
        #expect(signIn.0.status == 200 && signIn.1["status"] as? String == "verified")
        _ = try await browser.send("POST", "/v1/web/sign-in", ["machine": "win"])
        #expect(helper.machineSignIns.map(\.1) == [true, false])
        #expect(helper.machineSignIns.allSatisfy { $0.0 == "win" && $0.2 == device })

        for action in ["start", "shutDown", "suspend"] {
            let (answer, body) = try await browser.send("POST", "/v1/web/power", ["machine": "dev", "action": action])
            #expect(answer.status == 200 && body["powered"] as? String == action, "\(action)")
        }
        #expect(helper.powers.map(\.0) == [.start, .shutDown, .suspend])
        #expect(helper.powers.allSatisfy { $0.1 == "dev" && $0.2 == device })
    }

    // A newer snapshot comes back with its code, for the page to ask again.
    @Test func undoRevertsOnlyToTheSnapshotThePageAskedAbout() async throws {
        var browser = await signedIn()
        let none = try await browser.send("POST", "/v1/web/session-undo", ["machine": "win"])
        #expect(none.0.status == 200 && none.1["undo"] is NSNull)

        let snapshot = UUID()
        let made = Date(timeIntervalSince1970: 1_800_000_000)
        helper.setSessionUndo(
            RemoteSessionUndo(snapshot: snapshot, createdAt: made, agent: "claude", savedFirst: .wholeMachine),
            of: "win")
        let read = try await browser.send("POST", "/v1/web/session-undo", ["machine": "win"])
        let undo = try #require(read.1["undo"] as? [String: Any])
        #expect(undo["snapshot"] as? String == snapshot.uuidString && undo["agent"] as? String == "claude")
        #expect(undo["savedFirst"] as? String == ConfirmationWords.savedFirst(.wholeMachine))
        #expect((undo["createdAt"] as? String).flatMap { try? Date($0, strategy: .iso8601) } == made)

        let stale = try await browser.send(
            "POST", "/v1/web/undo", ["machine": "win", "snapshot": UUID().uuidString])
        #expect(stale.0.status == 409 && stale.1["code"] as? String == "sessionSnapshotChanged")
        let undone = try await browser.send(
            "POST", "/v1/web/undo", ["machine": "win", "snapshot": snapshot.uuidString])
        #expect(undone.0.status == 200 && undone.1["undone"] as? Bool == true)
        #expect(helper.undos.map(\.1).last == snapshot && helper.undos.allSatisfy { $0.2 == passkey.id })
        #expect(helper.undoReads.map(\.1) == [passkey.id, passkey.id])
    }

    // A stream cut short parses as `{}`, which the page takes for no answer.
    @Test func thePageTellsEachAnswerFromOneCutShort() async throws {
        let context = try #require(JSContext())
        context.evaluateScript(WebScript.source)
        var browser = await signedIn()
        func answered(_ path: String, _ json: String) -> Bool {
            context.evaluateScript("OSM.answered('\(path)', \(json))")?.toBool() == true
        }
        let snapshot = UUID()
        let requests: [(String, [String: Any])] = [
            ("/v1/web/control", ["machine": "win", "change": "pause"]),
            ("/v1/web/sign-in", ["machine": "win"]),
            ("/v1/web/session-undo", ["machine": "win"]),
            ("/v1/web/power", ["machine": "dev", "action": "start"]),
            ("/v1/web/undo", ["machine": "win", "snapshot": snapshot.uuidString]),
        ]
        for (path, body) in requests {
            if path == "/v1/web/undo" {
                helper.setSessionUndo(
                    RemoteSessionUndo(snapshot: snapshot, createdAt: .now, agent: nil, savedFirst: nil), of: "win")
            }
            let (answer, _) = try await browser.send("POST", path, body)
            #expect(answer.status == 200, "\(path)")
            #expect(answered(path, String(decoding: answer.body, as: UTF8.self)), "\(path)")
            #expect(!answered(path, "{}"), "\(path)")
        }
        #expect(context.exception == nil, "\(String(describing: context.exception))")
        #expect(answered("/v1/web/machines", "[]") && answered("/v1/web/session/end", "{}"))
    }

    @Test func whatTheSavedFirstWordsSayIsTheMachineWindows() {
        let cases: [SavedBeforeRevert] = [
            .disk(runningWorkIsLost: true), .disk(runningWorkIsLost: false), .wholeMachine,
            .nothing(.volumeFull(path: "/Volumes/A")), .nothing(.volumeLow(path: "/Volumes/A", resumesAt: 1)),
            .nothing(.hostAsleep), .nothing(.person), .notAsked,
        ]
        for saved in cases {
            #expect(WebSessionUndo.savedFirst(saved) == ConfirmationWords.savedFirst(saved), "\(saved)")
        }
    }

    // osmatesd's refusal comes back with its words and its code.
    @Test func everyRefusal() async throws {
        var browser = await signedIn()
        var stranger = Browser(endpoint: browser.endpoint)
        let unsigned = try await stranger.send("POST", "/v1/web/control", ["machine": "win", "change": "pause"])
        #expect(unsigned.0.status == 401)
        stranger.cookie = String(repeating: "A", count: 43)
        #expect(
            try await stranger.send("POST", "/v1/web/power", ["machine": "win", "action": "start"]).0.status == 401)

        let endpoint = browser.endpoint
        let crossSite = browser.head("POST", "/v1/web/power", origin: "https://evil.example")
        #expect(endpoint.screen(crossSite)?.status == 403)
        #expect(endpoint.screen(browser.head("POST", "/v1/web/control", origin: nil))?.status == 403)
        var form = browser.head("POST", "/v1/web/sign-in")
        form.fields.removeAll { $0.name == "Content-Type" }
        form.fields.append(HTTPField("Content-Type", "text/plain"))
        #expect(endpoint.screen(form)?.status == 415)

        let malformed: [(String, [String: Any])] = [
            ("/v1/web/control", ["machine": "win", "change": "steal"]),
            ("/v1/web/control", ["machine": "win"]),
            ("/v1/web/control", ["machine": "", "change": "pause"]),
            ("/v1/web/control", ["machine": String(repeating: "a", count: 257), "change": "pause"]),
            ("/v1/web/power", ["machine": "win", "action": "forceStop"]),
            ("/v1/web/power", ["machine": "win", "action": "restart"]),
            ("/v1/web/undo", ["machine": "win", "snapshot": "latest"]),
            ("/v1/web/sign-in", ["machine": 7]),
            ("/v1/web/session-undo", [:]),
        ]
        for (path, body) in malformed {
            #expect(try await browser.send("POST", path, body).0.status == 400, "\(path) \(body)")
        }
        #expect(try await browser.send("GET", "/v1/web/power").0.status == 404)
        #expect(helper.machineRequests == 0, "nothing past the bounds reaches osmatesd")

        helper.refuseMachines(.deviceNotAllowed("a browser only shuts a machine down"))
        let refused = try await browser.send("POST", "/v1/web/power", ["machine": "win", "action": "shutDown"])
        #expect(refused.0.status == 409 && refused.1["code"] as? String == "deviceNotAllowed")
        #expect(refused.1["error"] as? String == "a browser only shuts a machine down")
    }

    // One at a time for a machine and kind, as a paired Mac's are; another machine or kind goes on.
    @Test func aPasskeysCommandsAreOneAMachineAndKind() async throws {
        let browser = await signedIn()
        helper.hold()
        let first = Task {
            var page = browser
            return try await page.send("POST", "/v1/web/power", ["machine": "win", "action": "shutDown"]).0.status
        }
        while helper.powers.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        var page = browser
        let again = try await page.send("POST", "/v1/web/power", ["machine": "win", "action": "suspend"])
        #expect(again.0.status == 409)
        let other = Task {
            var page = browser
            return try await page.send("POST", "/v1/web/power", ["machine": "dev", "action": "start"]).0.status
        }
        while helper.powers.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        helper.release()
        let statuses = [try await first.value, try await other.value]
        #expect(statuses == [200, 200])
        #expect(helper.powers.map(\.0) == [.shutDown, .start])
        #expect(try await page.send("POST", "/v1/web/power", ["machine": "win", "action": "start"]).0.status == 200)
    }

    func parts(_ reply: HTTPReply) async -> [HTTPReplyStream.Part] {
        guard case .stream(let stream) = reply else { return [] }
        var parts: [HTTPReplyStream.Part] = []
        for await part in stream.parts {
            parts.append(part)
        }
        return parts
    }

    // A slow answer's body is the same JSON a quick one has, a refusal included.
    @Test func aSlowCommandsAnswerStreamsSoTheBrowserKeepsWaiting() async throws {
        let page = await signedIn()
        let body = try JSONSerialization.data(withJSONObject: ["machine": "win", "change": "pause"])
        let quick = await parts(
            await page.endpoint.respond(to: page.head("POST", "/v1/web/control"), body: body, peer: "p"))
        guard case .answer(let answer)? = quick.first, quick.count == 1 else {
            Issue.record("\(quick)")
            return
        }
        #expect(answer.status == 200)

        let browser = await signedIn(answerWait: .milliseconds(50))
        helper.hold()
        let power = try JSONSerialization.data(withJSONObject: ["machine": "win", "action": "shutDown"])
        let reply = await browser.endpoint.respond(to: browser.head("POST", "/v1/web/power"), body: power, peer: "p")
        let collected = Task { await parts(reply) }
        try await Task.sleep(for: .milliseconds(200))
        helper.refuseMachines(.deviceNotAllowed("the machine went away"))
        helper.release()
        let slow = await collected.value
        guard slow.count == 2, case .begin(let fields) = slow[0], case .body(let data) = slow[1] else {
            Issue.record("\(slow)")
            return
        }
        #expect(fields.contains(HTTPField("Content-Type", "application/json")))
        let refusal = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(refusal["error"] as? String == "the machine went away")
        #expect(refusal["code"] as? String == "deviceNotAllowed")

        // Any other request is answered whole.
        let listed = await parts(
            await browser.endpoint.respond(to: browser.head("GET", "/v1/web/machines"), body: Data(), peer: "p"))
        #expect(listed.isEmpty, "not a stream")
    }

    // Each machine carries the keys its engine's keyboard takes and Send Keys as the remote window offers them.
    @Test func theListingSaysWhatEachMachinesKeyboardTakes() async throws {
        var browser = await signedIn()
        let (answer, _) = try await browser.send("GET", "/v1/web/machines")
        let listed = try #require(try JSONSerialization.jsonObject(with: answer.body) as? [[String: Any]])
        let machines = try await helper.machines(as: passkey.id)
        for (shown, machine) in zip(listed, machines) {
            let keys = try #require(shown["keys"] as? [String: Any])
            let keyboard = SendKeys.Keyboard(machine)
            let missing = Set(try #require(keys["missing"] as? [String]))
            #expect(missing == Set(Key.allCases.filter { !keyboard.takes($0, system: machine.system) }.map(\.rawValue)))
            let groups = try #require(keys["groups"] as? [[[String: Any]]])
            let expected = SendKeys.groups(for: machine.system, keyboard: keyboard)
            let titles = groups.map { $0.compactMap { $0["title"] as? String } }
            #expect(titles == expected.map { $0.map(SendKeysWords.title) })
            for (entries, sendKeys) in zip(groups, expected) {
                for (entry, keys) in zip(entries, sendKeys) {
                    let stroke = keys.keystroke
                    let names = entry["keys"] as? [String] ?? []
                    #expect(names.last == stroke.key.rawValue, "\(keys)")
                    #expect(Set(names.dropLast()) == Set(stroke.modifiers.map(\.key.rawValue)), "\(keys)")
                    #expect(entry["help"] as? String == SendKeysWords.help(keys, system: machine.system))
                }
            }
            let lacking = try #require(keys["lacking"] as? [[String: Any]])
            #expect(
                lacking.compactMap { $0["title"] as? String }
                    == SendKeys.lacking(for: machine.system, keyboard: keyboard).map(SendKeysWords.title))
        }
        // The engine's keyboard takes every key; Virtualization.framework's lacks some a Linux guest needs.
        let windows = try #require(listed.first?["keys"] as? [String: Any])
        #expect((windows["missing"] as? [String])?.isEmpty == true)
        let linux = try #require(listed.last?["keys"] as? [String: Any])
        let linuxMissing = Set(linux["missing"] as? [String] ?? [])
        #expect(linuxMissing.isSuperset(of: ["insert", "menu", "print-screen", "f21"]))
        #expect(!linuxMissing.contains("a") && !linuxMissing.contains("command"))
    }

    @Test func everySendKeysTitleIsTheAppsMenuWord() {
        let all: [SendKeys] =
            [
                .controlAltDelete, .taskManager, .windowsKey, .windowsV, .windowsL, .windowsR, .windowsE, .windowsD,
                .windowsShiftS, .altTab, .windowsTab, .printScreen, .altPrintScreen, .insert, .pause, .break,
                .scrollLock, .numLock, .menu, .commandTab, .spotlight, .missionControl, .forceQuit, .screenshot,
                .lockScreen,
            ] + (1...6).map(SendKeys.console)
        for keys in all {
            #expect(WebSendKeys.title(keys) == SendKeysWords.title(keys), "\(keys)")
            for system in [GuestOperatingSystem.windows, .linux, .macOS, nil] {
                #expect(WebSendKeys.help(keys, system: system) == SendKeysWords.help(keys, system: system))
            }
        }
    }

    // The helper parses the view's input before the worker, so input past its bounds ends the view first.
    @Test func aPagesKeysReachTheWorkerAsThePersonsAndInputPastTheBoundsEndsTheView() async throws {
        await sessions.follow([passkey])
        let views = FakeRemoteViewOpener()
        var browser = Browser(
            endpoint: WebEndpoint(
                site: TailnetWebTests.site, macName: "Studio", requests: helper, service: helper, sessions: sessions,
                signer: nil, views: views, viewChannel: { ViewSocket($0) }))
        browser.cookie = await sessions.open(passkey.id)
        let ticket = try #require(await browser.endpoint.admitView(browser.head("GET", "/v1/web/view?machine=win")))
        let (page, helperSide) = MemoryDeviceChannel.pair()
        let endpoint = browser.endpoint
        let serving = Task { await endpoint.serveView(ticket, on: helperSide) }
        var frames = page.frames.makeAsyncIterator()
        _ = await frames.next()
        let worker = ViewSocket(try #require(views.workers.first))
        var toWorker = worker.messages.makeAsyncIterator()

        // Ctrl+Alt+Delete as the Keys menu sends it: the modifiers down in order, the key, then up the other way.
        let entry = WebMachine.Keys.Entry(.controlAltDelete, system: .windows)
        let keys = entry.keys.compactMap(Key.init(rawValue:))
        #expect(keys == [.control, .option, .forwardDelete])
        let changes = keys.map(RemoteInput.keyDown) + keys.reversed().map(RemoteInput.keyUp)
        for (index, input) in changes.enumerated() {
            await page.send(
                binary: ViewMessage.input(ViewInputItem(sequence: UInt64(index + 1), after: 0, input: input)).encoded)
        }
        var received: [RemoteInput] = []
        for _ in changes {
            guard case .input(let item) = try ViewMessage.decode(try #require(await toWorker.next()), from: .toWorker)
            else { continue }
            received.append(item.input)
        }
        #expect(received == changes)
        #expect(received.prefix(3).allSatisfy(\.isPress) && !received.suffix(3).contains { $0.isPress })

        // A key no Key names never leaves the page; a text with a control character is past the bounds.
        var beep = ViewMessage.input(ViewInputItem(sequence: 7, after: 0, input: .text("a"))).encoded
        beep[beep.count - 1] = 0x07
        await page.send(binary: beep)
        #expect(try ViewMessage.decode(try #require(await frames.next()), from: .toViewer) == .ended(.malformed))
        #expect(await toWorker.next() == nil, "nothing past the bounds reaches the worker")
        await page.close(nil)
        await serving.value
    }
}
