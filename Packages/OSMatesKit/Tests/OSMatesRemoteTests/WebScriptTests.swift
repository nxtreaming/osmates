import Foundation
import JavaScriptCore
import OSMatesDomain
import Testing

@testable import OSMatesRemote

// The page's own logic, run in JavaScriptCore: keys by place, the view's messages both ways and its geometry, which
// must say what the host's Swift says.
@Suite struct WebScriptTests {
    let context: JSContext

    init() throws {
        context = try #require(JSContext())
        context.evaluateScript(WebScript.source)
        #expect(context.exception == nil, "\(String(describing: context.exception))")
    }

    func run(_ script: String) -> JSValue {
        let value = context.evaluateScript(script)
        #expect(context.exception == nil, "\(script): \(String(describing: context.exception))")
        context.exception = nil
        return value ?? JSValue(undefinedIn: context)
    }

    func data(_ script: String) -> Data {
        Base64URL.decode(run("OSM.encode64(\(script))").toString() ?? "") ?? Data()
    }

    @Test func everyKeyHasItsPlaceAndNothingElse() throws {
        let names = run("JSON.stringify(Object.values(OSM.KEYS))").toString() ?? "[]"
        let values = try JSONDecoder().decode([String].self, from: Data(names.utf8))
        #expect(values.count == Set(values).count)
        #expect(Set(values) == Set(Key.allCases.map(\.rawValue)))
        #expect(run("OSM.KEYS.KeyQ").toString() == "q" && run("OSM.KEYS.Backslash").toString() == "\\")
        #expect(
            run("OSM.KEYS.MetaLeft").toString() == "command"
                && run("OSM.KEYS.NumpadSubtract").toString() == "keypad-minus")
    }

    @Test func base64URLAndUTF8MatchSwifts() {
        let bytes = Data((0...255).map { UInt8($0) })
        #expect(run("OSM.encode64(OSM.decode64('\(Base64URL.encode(bytes))'))").toString() == Base64URL.encode(bytes))
        #expect(data("OSM.utf8('é 漢 🙂')") == Data("é 漢 🙂".utf8))
        #expect(run("OSM.text(OSM.utf8('é 漢 🙂'))").toString() == "é 漢 🙂")
    }

    @Test func inputsTheBrowserSendsDecodeAsTheWorkerReadsThem() throws {
        let point = ViewPoint(epoch: DisplayEpoch(rawValue: 7), x: 640, y: 401)
        let cases: [(String, RemoteInput)] = [
            ("{ kind: 'keyDown', key: 'a' }", .keyDown(.a)),
            ("{ kind: 'keyUp', key: 'right-command' }", .keyUp(.rightCommand)),
            ("{ kind: 'buttonDown', button: 1, point: { epoch: 7, x: 640, y: 401 } }", .buttonDown(.right, at: point)),
            ("{ kind: 'buttonUp', button: 0, point: { epoch: 7, x: 640, y: 401 } }", .buttonUp(.left, at: point)),
            ("{ kind: 'move', point: { epoch: 7, x: 640, y: 401 } }", .move(to: point)),
            (
                "{ kind: 'scroll', point: { epoch: 7, x: 640, y: 401 }, dx: -1.5, dy: 3 }",
                .scroll(at: point, deltaX: -1.5, deltaY: 3)
            ),
            ("{ kind: 'text', text: 'héllo' }", .text("héllo")),
        ]
        for (index, (script, input)) in cases.enumerated() {
            let bytes = data("OSM.encodeInput({ sequence: \(index + 1), after: 250, input: \(script) })")
            #expect(
                try ViewMessage.decode(bytes, from: .toWorker)
                    == .input(ViewInputItem(sequence: UInt64(index + 1), after: 250, input: input)), "\(script)")
        }
        #expect(
            try ViewMessage.decode(data("OSM.encodeAck(9, true)"), from: .toWorker) == .ack(sequence: 9, dropped: true))
        #expect(try ViewMessage.decode(data("OSM.alive()"), from: .toWorker) == .alive)
        #expect(try ViewMessage.decode(data("OSM.keyFrame()"), from: .toWorker) == .keyFrame)
        #expect(run("OSM.BUTTONS[1]").toInt32() == 2 && run("OSM.BUTTONS[2]").toInt32() == 1)
    }

    func decoded(_ message: ViewMessage, _ fields: String) -> String {
        let text = Base64URL.encode(message.encoded)
        return run("JSON.stringify((m => (\(fields)))(OSM.decode(OSM.decode64('\(text)').buffer)))").toString() ?? ""
    }

    @Test func theWorkersMessagesDecodeAsTheHostWritesThem() {
        let frame = ViewFrame(
            sequence: 41, epoch: DisplayEpoch(rawValue: 3), display: ViewPixels(width: 1920, height: 1080),
            mode: ViewPixels(width: 1280, height: 800), isKeyFrame: true, data: Data([0, 0, 0, 2, 9, 9]))
        #expect(
            decoded(
                .frame(frame), "[m.type, m.sequence, m.epoch, m.display.width, m.mode.height, m.key, m.data.length]")
                == #"["frame",41,3,1920,800,true,6]"#)
        let format = ViewStreamFormat(
            size: ViewPixels(width: 1280, height: 800), parameterSets: Data([1, 0x64, 0, 0x1F, 0xFF]))
        #expect(decoded(.stream(format), "[m.width, m.height, OSM.codec(m.avcC)]") == #"[1280,800,"avc1.64001f"]"#)
        #expect(decoded(.mark(milliseconds: 1250), "m.milliseconds") == "1250")
        #expect(decoded(.inputDone(through: 12), "m.through") == "12")
        #expect(
            decoded(
                .agentPointer(ViewPoint(epoch: DisplayEpoch(rawValue: 2), x: 5, y: 6)),
                "[m.point.epoch, m.point.x, m.point.y]")
                == "[2,5,6]")
        #expect(decoded(.agentPointer(nil), "m.point") == "null")
        #expect(
            decoded(
                .lease(ControlSummary(holder: "“claude” by Anthropic", name: "claude", isPaused: true)),
                "[m.lease.name, m.lease.paused]")
                == #"["claude",true]"#)
        #expect(decoded(.lease(nil), "m.lease") == "null")
        #expect(decoded(.held(.locked), "[m.type, m.code]") == #"["held",6]"#)
        #expect(decoded(.resumed, "m.type") == #""resumed""#)
        #expect(decoded(.ended(.machineStopped), "m.reason") == #""The machine stopped.""#)
        // Not a message toward the viewer, or one with a byte past its length, throws.
        let ack = Base64URL.encode(ViewMessage.ack(sequence: 1, dropped: false).encoded)
        #expect(
            run(
                "(() => { try { OSM.decode(OSM.decode64('\(ack)').buffer); return 'took'; } catch (e) { return 'refused'; } })()"
            ).toString() == "refused")
        let long = Base64URL.encode(ViewMessage.resumed.encoded + Data([0]))
        #expect(
            run(
                "(() => { try { OSM.decode(OSM.decode64('\(long)').buffer); return 'took'; } catch (e) { return 'refused'; } })()"
            ).toString() == "refused")
        // A reason the host's reader doesn't know, as `RemoteViewReason(code:)` refuses it.
        let unknown = Base64URL.encode(Data([0x07, 0, 0, 0, 1, 99]))
        #expect(RemoteViewReason(code: 99) == nil)
        #expect(
            run(
                "(() => { try { OSM.decode(OSM.decode64('\(unknown)').buffer); return 'took'; } catch (e) { return 'refused'; } })()"
            ).toString() == "refused")
    }

    @Test func pointsAreTheDisplaysPixelsAsViewGeometrySays() {
        let display = ViewPixels(width: 1920, height: 1080)
        let mode = ViewPixels(width: 1024, height: 768)
        let bounds = ViewRect(x: 0, y: 0, width: 800, height: 600)
        let video = ViewGeometry.video(mode: mode, in: bounds)
        let placement = ViewGeometry.placement(mode: mode, display: display)
        for (x, y) in [(400.0, 300.0), (0.0, 0.0), (799.0, 599.0), (123.4, 567.8)] {
            let expected = ViewGeometry.displayPoint(x: x, y: y, video: video, placement: placement, display: display)
            let script = """
                (() => { const v = OSM.video({ width: 1024, height: 768 }, { x: 0, y: 0, width: 800, height: 600 });
                  const p = OSM.placement({ width: 1024, height: 768 }, { width: 1920, height: 1080 });
                  const d = OSM.displayPoint(\(x), \(y), v, p, { width: 1920, height: 1080 });
                  return d.x + "," + d.y; })()
                """
            #expect(run(script).toString() == "\(expected.x),\(expected.y)")
        }
        #expect(
            run("JSON.stringify(OSM.placement({ width: 1920, height: 1080 }, { width: 1920, height: 1080 }))")
                .toString()
                == #"{"x":0,"y":0,"width":1920,"height":1080}"#)
    }

    // Read from the worker's bytes: shown on frames of its epoch while the lease drives, where ViewGeometry puts it,
    // with the machine window's motion; a pause, another epoch or none hides it until the next point.
    @Test func theAgentsPointerIsWhereViewGeometryPutsItWhileTheAgentDrives() throws {
        struct Place {
            let point: DisplayPoint
            let mode: ViewPixels
            let display: ViewPixels
            let bounds: ViewRect
            let kind: String
        }
        enum Step {
            case read(ViewMessage)
            case place(ViewRect, reduceMotion: Bool, Place?)
        }
        let wide = (mode: ViewPixels(width: 1280, height: 800), display: ViewPixels(width: 1920, height: 1080))
        let whole = (mode: ViewPixels(width: 1280, height: 800), display: ViewPixels(width: 1280, height: 800))
        func frame(_ epoch: UInt32, _ size: (mode: ViewPixels, display: ViewPixels)) -> ViewMessage {
            .frame(
                ViewFrame(
                    sequence: UInt64(epoch), epoch: DisplayEpoch(rawValue: epoch), display: size.display,
                    mode: size.mode, isKeyFrame: true, data: Data([0, 0, 0, 1, 9])))
        }
        func pointer(_ x: Int, _ y: Int, epoch: UInt32 = 3) -> ViewMessage {
            .agentPointer(ViewPoint(epoch: DisplayEpoch(rawValue: epoch), x: x, y: y))
        }
        func lease(paused: Bool) -> ViewMessage {
            .lease(ControlSummary(holder: "“claude” by Anthropic", name: "claude", isPaused: paused))
        }
        let big = ViewRect(x: 0, y: 0, width: 800, height: 600)
        let small = ViewRect(x: 0, y: 0, width: 400, height: 300)
        func at(_ x: Int, _ y: Int, _ size: (mode: ViewPixels, display: ViewPixels), _ bounds: ViewRect, _ kind: String)
            -> Place
        {
            Place(point: DisplayPoint(x: x, y: y), mode: size.mode, display: size.display, bounds: bounds, kind: kind)
        }
        let steps: [Step] = [
            .read(lease(paused: false)), .read(pointer(640, 400)), .place(big, reduceMotion: false, nil),
            .read(frame(3, wide)), .place(big, reduceMotion: false, at(640, 400, wide, big, "fade")),
            // Pixels in the bars, at the video's edge.
            .read(pointer(10, 100)), .place(big, reduceMotion: false, at(10, 100, wide, big, "glide")),
            .place(small, reduceMotion: false, at(10, 100, wide, small, "follow")),
            .read(pointer(11, 100)), .place(small, reduceMotion: false, at(11, 100, wide, small, "jump")),
            .read(pointer(1700, 1000)), .place(big, reduceMotion: true, at(1700, 1000, wide, big, "fade")),
            .read(pointer(5, 5, epoch: 4)), .place(big, reduceMotion: false, nil),
            .read(frame(4, whole)), .place(big, reduceMotion: false, at(5, 5, whole, big, "fade")),
            .read(lease(paused: true)), .place(big, reduceMotion: false, nil),
            .read(lease(paused: false)), .place(big, reduceMotion: false, nil),
            .read(pointer(5, 5, epoch: 4)), .place(big, reduceMotion: false, at(5, 5, whole, big, "fade")),
            .read(.agentPointer(nil)), .place(big, reduceMotion: false, nil),
            .read(pointer(9, 9, epoch: 4)), .read(.lease(nil)), .place(big, reduceMotion: false, nil),
        ]
        var script = "(() => { const p = OSM.agentPointer(), r = []; "
        var expected: [Place?] = []
        for step in steps {
            switch step {
            case .read(let message):
                script += "p.read(OSM.decode(OSM.decode64('\(Base64URL.encode(message.encoded))').buffer)); "
            case .place(let bounds, let reduceMotion, let place):
                let box = "{ x: 0, y: 0, width: \(bounds.width), height: \(bounds.height) }"
                script += "r.push(p.place(\(box), \(reduceMotion))); "
                expected.append(place)
            }
        }
        script += "return JSON.stringify(r); })()"
        let got = try #require(
            try JSONSerialization.jsonObject(with: Data((run(script).toString() ?? "").utf8)) as? [Any])
        try #require(got.count == expected.count)
        var last: (x: Double, y: Double)?
        for (index, (value, place)) in zip(got, expected).enumerated() {
            guard let place else {
                #expect(value is NSNull, "step \(index)")
                last = nil
                continue
            }
            let shown = try #require(value as? [String: Any], "step \(index)")
            let motion = try #require(shown["motion"] as? [String: Any])
            let spot = ViewGeometry.videoPoint(
                of: place.point, video: ViewGeometry.video(mode: place.mode, in: place.bounds),
                placement: ViewGeometry.placement(mode: place.mode, display: place.display))
            let x = try #require(shown["x"] as? Double)
            let y = try #require(shown["y"] as? Double)
            #expect(abs(x - spot.x) < 1e-9 && abs(y - spot.y) < 1e-9, "step \(index)")
            #expect(shown["name"] as? String == "claude" && motion["kind"] as? String == place.kind, "step \(index)")
            let milliseconds = try #require(motion["milliseconds"] as? Double)
            switch place.kind {
            case "fade": #expect(milliseconds == 100)
            case "glide":
                // ADR-0085's glide: 0.12 seconds and 1 second for 2000 points, at most 0.4.
                let from = try #require(last)
                let distance = hypot(spot.x - from.x, spot.y - from.y)
                #expect(abs(milliseconds - min(0.4, 0.12 + distance / 2000) * 1000) < 1e-6)
            default: #expect(milliseconds == 0)
            }
            last = (spot.x, spot.y)
        }
    }

    @Test func theLeaseLineSaysWhoDrivesAndThatThePersonPausedIt() {
        let holder = "“claude” by Anthropic"
        #expect(
            decoded(.lease(ControlSummary(holder: holder, name: "claude", isPaused: false)), "OSM.leaseWords(m.lease)")
                == #""“claude” by Anthropic is using this machine. Click, tap or type in the view to take control.""#)
        #expect(
            decoded(.lease(ControlSummary(holder: holder, name: "claude", isPaused: true)), "OSM.leaseWords(m.lease)")
                == #""You have control. “claude” is paused.""#)
        #expect(decoded(.lease(nil), "OSM.leaseWords(m.lease)") == #""""#)
    }

    static func literal(_ text: String) -> String {
        String(decoding: (try? JSONEncoder().encode(text)) ?? Data(#""""#.utf8), as: UTF8.self)
    }

    @Test func textGoesInTheHostsPiecesAtTheHostsAllowance() throws {
        let texts = [
            "hello", "Hello, World!", "aAaA?!", "tab\there\nand a line", "Grüße aus Köln", "🙂👍 done",
            "e\u{301}t\u{E9}", String(repeating: "a", count: 100), String(repeating: "A?b", count: 40), "beep\u{7}",
            "",
        ]
        for text in texts {
            let script = "JSON.stringify([OSM.pieces(\(Self.literal(text))), OSM.keyChanges(\(Self.literal(text)))])"
            let json = Data((run(script).toString() ?? "").utf8)
            let (pieces, changes) = try JSONDecoder().decode(Pieces.self, from: json).values
            #expect(pieces == RemoteInput.pieces(of: text), "\(text)")
            #expect(changes == InputAction.estimatedKeyChanges(typing: text), "\(text)")
            for piece in pieces ?? [] {
                #expect(RemoteInput.text(piece).isWithinBounds, "\(piece)")
                let allowance = run("OSM.allowance({ kind: 'text', text: \(Self.literal(piece)) })").toInt32()
                #expect(Duration.milliseconds(allowance) == ViewInputAllowance.of(.text(piece)), "\(piece)")
            }
        }
        let point = ViewPoint(epoch: DisplayEpoch(rawValue: 1), x: 2, y: 3)
        for (script, input) in [
            ("{ kind: 'move', point: { epoch: 1, x: 2, y: 3 } }", RemoteInput.move(to: point)),
            ("{ kind: 'keyDown', key: 'a' }", .keyDown(.a)),
            ("{ kind: 'buttonUp', button: 0, point: { epoch: 1, x: 2, y: 3 } }", .buttonUp(.left, at: point)),
            (
                "{ kind: 'scroll', point: { epoch: 1, x: 2, y: 3 }, dx: 0, dy: 1 }",
                .scroll(at: point, deltaX: 0, deltaY: 1)
            ),
        ] {
            #expect(Duration.milliseconds(run("OSM.allowance(\(script))").toInt32()) == ViewInputAllowance.of(input))
        }
    }

    // Decodes `[pieces or null, changes]`.
    struct Pieces: Decodable {
        let values: ([String]?, Int)

        init(from decoder: any Decoder) throws {
            var container = try decoder.unkeyedContainer()
            values = (try container.decode([String]?.self), try container.decode(Int.self))
        }
    }

    // The same steps through the page's window and the host's ViewerInput say the same, item for item.
    @Test func inputKeepsTheWorkersWindowAsViewerInputDoes() {
        enum Step {
            case mark(UInt64)
            case make(String, RemoteInput, at: Int)
            case send
            case done(UInt64)
            case stalled(at: Int)
        }
        let point = ViewPoint(epoch: DisplayEpoch(rawValue: 1), x: 5, y: 5)
        let key = ("{ kind: 'keyDown', key: 'a' }", RemoteInput.keyDown(.a))
        let text = ("{ kind: 'text', text: 'aAaAaAaAaAaAaAaA' }", RemoteInput.text("aAaAaAaAaAaAaAaA"))
        let move = ("{ kind: 'move', point: { epoch: 1, x: 5, y: 5 } }", RemoteInput.move(to: point))
        var steps: [Step] = [.make(key.0, key.1, at: 0), .mark(250)]
        steps += [Step](repeating: .make(key.0, key.1, at: 10), count: 3) + [.send]
        steps += [.make(text.0, text.1, at: 100), .send, .make(text.0, text.1, at: 200), .send]
        steps += [Step](repeating: .make(key.0, key.1, at: 300), count: 8)
        steps += [.make(move.0, move.1, at: 400), .make(move.0, move.1, at: 410), .send, .mark(100), .mark(500)]
        steps += [.done(3), .send, .done(4), .send, .done(99), .stalled(at: 10_009), .stalled(at: 10_201)]

        var swift = ViewerInput()
        var expected: [String] = []
        var script = "(() => { const q = OSM.viewerInput(), r = []; "
        for step in steps {
            switch step {
            case .mark(let milliseconds):
                expected.append("\(swift.read(mark: milliseconds))")
                script += "r.push(String(q.read(\(milliseconds)))); "
            case .make(let js, let input, let at):
                let outcome: String =
                    switch swift.make(input, at: .milliseconds(at)) {
                    case .accepted: "accepted"
                    case .notReady: "notReady"
                    case .stalled: "stalled"
                    }
                expected.append(outcome)
                script += "r.push(q.make(\(js), \(at))); "
            case .send:
                expected.append(
                    swift.sendable().map { Base64URL.encode(ViewMessage.input($0).encoded) }.joined(separator: ","))
                script += "r.push(q.sendable().map((i) => OSM.encode64(OSM.encodeInput(i))).join(',')); "
            case .done(let through):
                expected.append("\(swift.done(through: through))")
                script += "r.push(String(q.done(\(through)))); "
            case .stalled(let at):
                expected.append("\(swift.isStalled(at: .milliseconds(at)))")
                script += "r.push(String(q.stalled(\(at)))); "
            }
        }
        script += "return JSON.stringify(r); })()"
        let got = (try? JSONDecoder().decode([String].self, from: Data((run(script).toString() ?? "").utf8))) ?? []
        #expect(got == expected)
        #expect(expected.contains("stalled") && expected.contains("notReady"))
    }

    // An acknowledgment names the oldest frame not yet acknowledged, as the worker's ledger takes them, whatever the
    // decoder did with the frames after it.
    @Test func framesAreAcknowledgedOldestFirst() throws {
        let script = """
            (() => { const sent = [], a = OSM.frameAcks((bytes) => sent.push(OSM.encode64(bytes))), r = [];
              r.push(a.arrive(1, true), a.arrive(2, true), a.arrive(3, true));
              a.shown();
              r.push(a.arrive(4, false));
              a.flush();
              r.push(a.arrive(5, true));
              a.shown();
              return JSON.stringify([r, sent]); })()
            """
        let json = try JSONSerialization.jsonObject(with: Data((run(script).toString() ?? "").utf8)) as? [Any]
        #expect(json?.first as? [Bool] == [true, true, false, false, true])
        let acks: [(UInt64, Bool)] = [(1, false), (2, true), (3, true), (4, true), (5, false)]
        #expect(
            json?.last as? [String] == acks.map { Base64URL.encode(ViewMessage.ack(sequence: $0, dropped: $1).encoded) }
        )
    }

    @Test func theOpeningFrameIsReadAsTheHelperWritesIt() {
        let opened = String(decoding: WebEndpoint.encoded(WebEndpoint.ViewOpening(opened: true)), as: UTF8.self)
        #expect(run("JSON.stringify(OSM.opening(\(Self.literal(opened))))").toString() == #"{"opened":true}"#)
        let refused = String(
            decoding: WebEndpoint.encoded(WebEndpoint.ViewOpening(error: "dev is viewed from 2 places already.")),
            as: UTF8.self)
        #expect(
            run("OSM.opening(\(Self.literal(refused))).error").toString() == "dev is viewed from 2 places already.")
        #expect(run("OSM.opening('not json').opened").toBool() == false)
        #expect(run("OSM.opening('{\"opened\":\"yes\"}').error").toString() == "This Mac didn't open the view.")
    }
}
