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
        #expect(decoded(.held(.locked), "[m.code, m.reason]") == #"[6,"The machine's screen is locked."]"#)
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

    @Test func inputWaitsForTheWorkersAnswerWithinItsBounds() {
        let script = """
            (() => { let sent = 0; const q = OSM.inputQueue(() => { sent += 1; });
              const move = { kind: 'move', point: { epoch: 1, x: 1, y: 1 } };
              const key = { kind: 'keyDown', key: 'a' };
              const r = [];
              for (let i = 0; i < 8; i++) q.push(move);
              r.push(q.push(move));
              for (let i = 0; i < 24; i++) q.push(key);
              r.push(q.push(key));
              q.answered(32);
              r.push(q.push(key));
              return JSON.stringify([r, sent, q.waiting()]); })()
            """
        #expect(run(script).toString() == "[[false,null,true],33,1]")
    }
}
