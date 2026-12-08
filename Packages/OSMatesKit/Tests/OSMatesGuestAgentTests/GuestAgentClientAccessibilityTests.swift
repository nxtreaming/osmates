import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesGuestAgent

// accessibility/tree and accessibility/act (ADR-0058, ADR-0081, ADR-0146), against an agent that answers as a script
// says.
@Suite(.timeLimit(.minutes(1))) struct GuestAgentClientAccessibilityTests {
    // The size the worker shows, which a tree without a display takes.
    static let shown = (width: 1280, height: 800)

    static func element(_ ref: String, depth: Int, extra: [String: Any] = [:]) -> [String: Any] {
        [
            "ref": ref, "depth": depth, "role": "button", "native": "Button", "name": "OK",
            "box": [10, 20, 80, 30], "states": ["focusable"], "actions": ["invoke", "focus"],
        ].merging(extra) { $1 }
    }

    static func tree(_ elements: [[String: Any]], extra: [String: Any] = [:]) -> [String: Any] {
        [
            "display": ["width": 2880, "height": 1800], "scope": "focused", "elements": elements,
            "walked": elements.count, "listed": elements.count, "truncated": NSNull(), "elapsedMs": 63,
        ].merging(extra) { $1 }
    }

    final class Asked: Sendable {
        private let log = Mutex<[(method: String, params: Data)]>([])

        func record(_ method: String, _ params: [String: Any]) {
            let json = (try? JSONSerialization.data(withJSONObject: params)) ?? Data()
            log.withLock { $0.append((method, json)) }
        }

        var last: (method: String, params: [String: Any])? {
            log.withLock { $0.last }.map { entry in
                (entry.method, (try? JSONSerialization.jsonObject(with: entry.params) as? [String: Any]) ?? [:])
            }
        }
    }

    static func answering(_ result: [String: Any], asked: Asked = Asked()) throws -> ScriptedAgent {
        let json = try JSONSerialization.data(withJSONObject: result)
        return try ScriptedAgent { id, method, params, _ in
            asked.record(method, params)
            return .send([ScriptedAgent.result(id, try! JSONSerialization.jsonObject(with: json))])
        }
    }

    @Test func readsATree() async throws {
        let asked = Asked()
        let agent = try Self.answering(
            Self.tree(
                [
                    Self.element(
                        "kqzxw1", depth: 0, extra: ["role": "window", "native": "Window", "app": "Notepad.exe"]),
                    Self.element("kqzxw2", depth: 1, extra: ["value": "Xin chào", "valueCut": true, "id": "TextBox"]),
                ], extra: ["scope": "screen"]), asked: asked)
        let client = try await agent.connect()
        let request = AccessibilityTreeRequest(scope: .screen, maximumDepth: 12, maximumElements: 900)

        let tree = try await client.accessibilityTree(request, epoch: 0xAB, display: Self.shown)

        let params = try #require(asked.last?.params)
        #expect(asked.last?.method == "accessibility/tree")
        #expect(params["scope"] as? String == "screen" && params["ref"] == nil)
        #expect(params["maxDepth"] as? Int == 12 && params["maxElements"] as? Int == 900)
        #expect(params["offscreen"] as? Bool == false && params["timeoutMs"] as? Int == 5000)
        #expect(params["epoch"] as? String == "00000000000000ab")
        #expect(tree.displayWidth == 2880 && tree.displayHeight == 1800 && tree.scope == .screen)
        #expect(tree.elapsed == .milliseconds(63) && tree.truncation == nil)
        let field = try #require(tree.elements.last)
        #expect(field.value == "Xin chào" && field.isValueCut && field.identifier == "TextBox")
        #expect(field.box == ElementBox(x: 10, y: 20, width: 80, height: 30))
        #expect(field.actions == [.invoke, .focus] && field.states == [.focusable])
        #expect(tree.elements.first?.app == "Notepad.exe" && tree.elements.first?.role == .window)
        #expect(client.isConnected)
    }

    // The guest is untrusted: what breaks the protocol closes the connection.
    @Test(arguments: [
        "role", "state", "action", "box", "overflow", "wide", "depth", "duplicate", "control", "count", "display",
        "scope", "truncated",
    ])
    func closesOnATreeThatBreaksTheProtocol(_ fault: String) async throws {
        let root = Self.element("kqzxw1", depth: 0)
        let child = Self.element("kqzxw2", depth: 1)
        let tree: [String: Any] =
            switch fault {
            case "role": Self.tree([Self.element("kqzxw1", depth: 0, extra: ["role": "widget"])])
            case "state": Self.tree([Self.element("kqzxw1", depth: 0, extra: ["states": ["sleepy"]])])
            case "action": Self.tree([Self.element("kqzxw1", depth: 0, extra: ["actions": ["press"]])])
            case "box": Self.tree([Self.element("kqzxw1", depth: 0, extra: ["box": [2800, 0, 100, 10]])])
            case "overflow": Self.tree([Self.element("kqzxw1", depth: 0, extra: ["box": [Int.max, 0, 1, 1]])])
            case "wide": Self.tree([Self.element("kqzxw1", depth: 0, extra: ["box": [1, 0, Int.max, 10]])])
            case "depth": Self.tree([root, Self.element("kqzxw2", depth: 2)])
            case "duplicate": Self.tree([root, Self.element("kqzxw1", depth: 1)])
            case "control": Self.tree([Self.element("kqzxw1", depth: 0, extra: ["name": "a\u{9B}b"])])
            case "count": Self.tree([root, child], extra: ["walked": 501])
            case "display": Self.tree([root], extra: ["display": ["width": 0, "height": 1800]])
            case "scope": Self.tree([root], extra: ["scope": "element"])
            default: Self.tree([root], extra: ["truncated": "patience"])
            }
        let client = try await Self.answering(tree).connect()

        await #expect(throws: ServiceError.self) {
            try await client.accessibilityTree(AccessibilityTreeRequest(), epoch: 1, display: Self.shown)
        }
        #expect(!client.isConnected, "\(fault)")
    }

    // A Linux Wayland desktop that does not say where its windows are: no display, no box, and the size shown.
    @Test func aTreeWithoutADisplayTakesTheShownSize() async throws {
        var answer = Self.tree([Self.element("kqzxw1", depth: 0, extra: ["box": NSNull()])])
        answer["display"] = nil
        let client = try await Self.answering(answer).connect()

        let tree = try await client.accessibilityTree(AccessibilityTreeRequest(), epoch: 1, display: Self.shown)

        #expect(tree.displayWidth == 1280 && tree.displayHeight == 800)
        #expect(tree.elements.first?.box == nil)
        #expect(client.isConnected)
    }

    // A machine without a display shows no size: a tree with a display of its own keeps it, and one without fails
    // without closing the connection.
    @Test func aMachineWithoutADisplayTakesOnlyATreeWithItsOwn() async throws {
        let own = try await Self.answering(Self.tree([Self.element("kqzxw1", depth: 0)])).connect()
        let tree = try await own.accessibilityTree(AccessibilityTreeRequest(), epoch: 1, display: nil)
        #expect(tree.displayWidth == 2880 && tree.displayHeight == 1800)

        var answer = Self.tree([Self.element("kqzxw1", depth: 0, extra: ["box": NSNull()])])
        answer["display"] = nil
        let client = try await Self.answering(answer).connect()
        await #expect(throws: ServiceError.elementsWithoutAScreen) {
            try await client.accessibilityTree(AccessibilityTreeRequest(), epoch: 1, display: nil)
        }
        #expect(client.isConnected)
    }

    @Test func aTreeWithoutADisplayMayNotHaveBoxes() async throws {
        var answer = Self.tree([Self.element("kqzxw1", depth: 0)])
        answer["display"] = nil
        let client = try await Self.answering(answer).connect()

        await #expect(throws: ServiceError.self) {
            try await client.accessibilityTree(AccessibilityTreeRequest(), epoch: 1, display: Self.shown)
        }
        #expect(!client.isConnected)
    }

    @Test func actsOnARef() async throws {
        let asked = Asked()
        let agent = try Self.answering(
            ["pattern": "Value", "answered": true, "effect": "changed", "element": Self.element("kqzxw7", depth: 0)],
            asked: asked)
        let client = try await agent.connect()
        let action = ElementAction(ref: "kqzxw7", kind: .setValue, value: "display", timeout: .seconds(3))

        let result = try await client.act(action, epoch: 1)

        let params = try #require(asked.last?.params)
        #expect(asked.last?.method == "accessibility/act")
        #expect(params["ref"] as? String == "kqzxw7" && params["action"] as? String == "setValue")
        #expect(params["value"] as? String == "display" && params["timeoutMs"] as? Int == 3000)
        #expect(params["epoch"] as? String == "0000000000000001")
        #expect(result.pattern == .value && result.isAnswered && result.effect == .changed)
        #expect(result.element?.ref == "kqzxw7")

        let gone = try await Self.answering([
            "pattern": "Invoke", "answered": true, "effect": "gone", "element": NSNull(),
        ])
        .connect()
        let closed = try await gone.act(ElementAction(ref: "kqzxw7", kind: .invoke), epoch: 1)
        #expect(closed.effect == .gone && closed.element == nil)
    }

    @Test func closesOnAResultForAnotherAction() async throws {
        let client = try await Self.answering(["pattern": "Toggle", "answered": true, "effect": "changed"]).connect()

        await #expect(throws: ServiceError.self) {
            try await client.act(ElementAction(ref: "kqzxw7", kind: .focus), epoch: 1)
        }
        #expect(!client.isConnected)
    }

    @Test func closesOnAnActedElementWhoseBoxOverflows() async throws {
        let element = Self.element("kqzxw7", depth: 0, extra: ["box": [Int.max, 0, 1, 1]])
        let client = try await Self.answering([
            "pattern": "Invoke", "answered": true, "effect": "unknown", "element": element,
        ])
        .connect()

        await #expect(throws: ServiceError.self) {
            try await client.act(ElementAction(ref: "kqzxw7", kind: .invoke), epoch: 1)
        }
        #expect(!client.isConnected)
    }

    static func refusing(_ code: Int, _ message: String, _ details: [String: Any]?) throws -> ScriptedAgent {
        let json = try details.map { try JSONSerialization.data(withJSONObject: $0) }
        return try ScriptedAgent { id, _, _, _ in
            .send([
                ScriptedAgent.error(
                    id, code: code, message: message,
                    details: json.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
            ])
        }
    }

    @Test func aStaleRefNamesItsElement() async throws {
        let client = try await Self.refusing(
            -32010, "element kqzxw7 is stale: it is gone", ["ref": "kqzxw7", "reason": "it is gone"]
        )
        .connect()

        await #expect(throws: ServiceError.staleElement(ref: "kqzxw7", reason: "it is gone")) {
            try await client.act(ElementAction(ref: "kqzxw7", kind: .invoke), epoch: 1)
        }
        #expect(client.isConnected)
        let error = ServiceError.staleElement(ref: "kqzxw7", reason: "it is gone")
        #expect(
            error.description
                == "Element kqzxw7 is no longer in the guest's accessibility tree: it is gone. Read the elements again."
        )

        for details: [String: Any]? in [
            nil, ["ref": "KQZXW7", "reason": "it is gone"], ["ref": 7, "reason": "it is gone"], ["ref": "kqzxw7"],
        ] {
            let malformed = try await Self.refusing(-32010, "stale", details).connect()
            await #expect(throws: ServiceError.self) {
                try await malformed.act(ElementAction(ref: "kqzxw7", kind: .invoke), epoch: 1)
            }
            #expect(!malformed.isConnected, "\(String(describing: details))")
        }
    }

    @Test func aPromptNamesItselfAndHowToAnswerIt() async throws {
        let message = "a User Account Control prompt shows, which no program of the user's can read"
        let client = try await Self.refusing(-32008, message, ["user": "me", "prompt": "elevation"]).connect()

        await #expect(throws: ServiceError.guestPromptShows(machine: nil, user: "me")) {
            try await client.accessibilityTree(AccessibilityTreeRequest(), epoch: 1, display: Self.shown)
        }
        let text = ServiceError.guestPromptShows(machine: nil, user: "me").description
        #expect(text.contains("User Account Control prompt") && text.contains("with keys"))

        for details: [String: Any] in [["user": "me", "prompt": "credentials"], ["prompt": "elevation"]] {
            let other = try await Self.refusing(-32008, message, details).connect()
            await #expect(throws: ServiceError.self) {
                try await other.accessibilityTree(AccessibilityTreeRequest(), epoch: 1, display: Self.shown)
            }
            #expect(!other.isConnected, "\(details)")
        }
    }

    // macOS has not allowed OSMates Agent: the message tells the person where to allow it, in the pane of the guest's
    // version, which the caller adds (ADR-0081).
    @Test func aMissingPermissionIsItsOwnError() async throws {
        let message = "macOS has not allowed OSMates Agent to use accessibility features"
        let client = try await Self.refusing(-32011, message, ["permission": "accessibility"]).connect()

        await #expect(throws: ServiceError.guestAccessibilityNotAllowed(nil)) {
            try await client.accessibilityTree(AccessibilityTreeRequest(), epoch: 1, display: Self.shown)
        }
        await #expect(throws: ServiceError.guestAccessibilityNotAllowed(nil)) {
            try await client.act(ElementAction(ref: "kqzxw7", kind: .invoke), epoch: 1)
        }
        #expect(client.isConnected)
        let text = ServiceError.guestAccessibilityNotAllowed(.deviceControlAndDataAccess).description
        #expect(text.contains("A person at the machine's window allows it once"))
        #expect(
            text.contains("otherwise in System Settings > Privacy & Security > Device Control and Data Access, by"),
            "\(text)")
        #expect(text.contains("Clones of the machine keep it."))
        #expect(
            ServiceError.guestAccessibilityNotAllowed(.accessibility).description.contains(
                "System Settings > Privacy & Security > Accessibility, by turning on OSMates Agent."))
        #expect(
            ServiceError.guestAccessibilityNotAllowed(nil).description.contains(
                "System Settings > Privacy & Security > Device Control and Data Access (Accessibility before macOS "
                    + "27), by"))
    }

    // Only exactly {"permission": "accessibility"} is the permission's error (ADR-0081 point 14).
    @Test func otherPermissionDataClosesTheConnection() async throws {
        let message = "macOS has not allowed OSMates Agent to use accessibility features"
        for details: [String: Any]? in [
            nil, ["permission": "screen"], ["permission": "accessibility", "user": "me"], ["permission": 7], [:],
            ["permission": "accessibility", "scope": "all"], ["permission": "accessibility", "user": NSNull()],
        ] {
            let client = try await Self.refusing(-32011, message, details).connect()
            await #expect(throws: ServiceError.self) {
                try await client.accessibilityTree(AccessibilityTreeRequest(), epoch: 1, display: Self.shown)
            }
            #expect(!client.isConnected, "\(String(describing: details))")
        }
    }

    // AX's roles and natives pass the vocabulary check.
    @Test func macOSRolesPass() async throws {
        let client = try await Self.answering(
            Self.tree([
                Self.element(
                    "kqzxw1", depth: 0,
                    extra: ["role": "window", "native": "AXWindow:AXStandardWindow", "app": "System Settings"]),
                Self.element("kqzxw2", depth: 1, extra: ["role": "heading", "native": "AXHeading", "name": "Wi-Fi"]),
                Self.element(
                    "kqzxw3", depth: 1,
                    extra: [
                        "role": "switch", "native": "AXCheckBox:AXSwitch", "states": ["checked", "focusable"],
                        "actions": ["invoke", "toggle", "focus"],
                    ]),
                Self.element(
                    "kqzxw4", depth: 1,
                    extra: [
                        "role": "textbox", "native": "AXTextField:AXSearchField", "value": "Displays",
                        "actions": ["setValue", "focus"],
                    ]),
            ])
        )
        .connect()

        let tree = try await client.accessibilityTree(AccessibilityTreeRequest(), epoch: 1, display: Self.shown)

        #expect(tree.elements.map(\.role) == [.window, .heading, .switch, .textbox])
        #expect(tree.elements[3].native == "AXTextField:AXSearchField")
        #expect(client.isConnected)
    }

    @Test func readsTheGuestsAccessibilityPermission() async throws {
        for (reported, allowed) in [("allowed", true), ("notAllowed", false)] as [(String?, Bool?)] + [(nil, nil)] {
            var session: [String: Any] = [
                "graphical": true, "user": "me", "loginScreen": false, "locked": NSNull(), "dialogs": [],
            ]
            session["accessibility"] = reported
            let json = try JSONSerialization.data(withJSONObject: session)
            let agent = try ScriptedAgent { id, _, _, _ in
                .send([ScriptedAgent.result(id, try! JSONSerialization.jsonObject(with: json))])
            }
            let client = try await agent.connect()
            #expect(
                try await client.sessionState()
                    == GuestSessionState(isGraphical: true, user: "me", isAccessibilityAllowed: allowed),
                "\(String(describing: reported))")
        }

        let other = try ScriptedAgent { id, _, _, _ in
            .send([
                ScriptedAgent.result(
                    id,
                    [
                        "graphical": true, "user": "me", "loginScreen": false, "locked": NSNull(), "dialogs": [],
                        "accessibility": "maybe",
                    ])
            ])
        }
        let client = try await other.connect()
        await #expect(throws: ServiceError.self) { try await client.sessionState() }
        #expect(!client.isConnected)
    }

    // An agent's message is printed with its control and bidi characters escaped.
    @Test func escapesWhatTheAgentSays() async throws {
        let client = try await Self.refusing(-32000, "button \"OK\" \u{1B}[2J is\u{202E} disabled", nil).connect()

        await #expect(throws: ServiceError.guestRequestFailed("button \"OK\" \\u{1b}[2J is\\u{202e} disabled")) {
            try await client.act(ElementAction(ref: "kqzxw7", kind: .invoke), epoch: 1)
        }
        let stale = try await Self.refusing(
            -32010, "element kqzxw7 is stale", ["ref": "kqzxw7", "reason": "it is \u{202E}gone\u{1B}"]
        )
        .connect()
        await #expect(throws: ServiceError.staleElement(ref: "kqzxw7", reason: "it is \\u{202e}gone ")) {
            try await stale.act(ElementAction(ref: "kqzxw7", kind: .invoke), epoch: 1)
        }
    }

    static func closeReason(_ call: () async throws -> Void) async -> String? {
        do {
            try await call()
            return nil
        } catch ServiceError.guestAgentUnavailable(let reason) {
            return reason
        } catch {
            return nil
        }
    }

    // Every later call repeats the reason the connection closed, so the guest's text in it is short and escaped.
    @Test(arguments: [
        "role", "state", "action", "ref", "depth", "scope", "truncated", "pattern", "effect", "acted", "prompt",
    ])
    func aCloseReasonQuotesTheGuestShortAndEscaped(_ field: String) async throws {
        let text = "\u{202E}\u{9B}" + String(repeating: "x", count: 100_000)
        let element = { (extra: [String: Any]) in Self.element("kqzxw7", depth: 0, extra: extra) }
        let agent =
            switch field {
            case "role": try Self.answering(Self.tree([element(["role": text])]))
            case "state": try Self.answering(Self.tree([element(["states": [text]])]))
            case "action": try Self.answering(Self.tree([element(["actions": [text]])]))
            case "ref": try Self.answering(Self.tree([element(["ref": text])]))
            case "depth": try Self.answering(Self.tree([element(["ref": text, "depth": 3])]))
            case "scope": try Self.answering(Self.tree([element([:])], extra: ["scope": text]))
            case "truncated": try Self.answering(Self.tree([element([:])], extra: ["truncated": text]))
            case "pattern": try Self.answering(["pattern": text, "answered": true, "effect": "changed"])
            case "effect": try Self.answering(["pattern": "Invoke", "answered": true, "effect": text])
            case "acted":
                try Self.answering([
                    "pattern": "Invoke", "answered": true, "effect": "unknown",
                    "element": element(["ref": text, "depth": 1]),
                ])
            default: try Self.refusing(-32008, "a prompt shows", ["user": "me", "prompt": text])
            }
        let client = try await agent.connect()
        let call = {
            if ["pattern", "effect", "acted"].contains(field) {
                _ = try await client.act(ElementAction(ref: "kqzxw7", kind: .invoke), epoch: 1)
            } else {
                _ = try await client.accessibilityTree(AccessibilityTreeRequest(), epoch: 1, display: Self.shown)
            }
        }

        let reason = try #require(await Self.closeReason(call), "\(field)")

        let quoted = "\"\\u{202e}\\u{9b}" + String(repeating: "x", count: GuestText.maximumQuoted - 2) + "…\""
        #expect(reason.contains(quoted), "\(field)")
        #expect(!reason.unicodeScalars.contains { $0 == "\u{202E}" || $0 == "\u{9B}" }, "\(field)")
        #expect(reason.count < quoted.count + 100, "\(field)")
        #expect(await Self.closeReason(call) == reason, "\(field)")
    }

    @Test func aLinuxGuestWithoutADesktopHasNoTree() async throws {
        let reason = "a Linux guest without a desktop has no accessibility tree"
        let client = try await Self.refusing(-32007, reason, nil).connect()

        await #expect(throws: ServiceError.guestFeatureUnavailable(reason)) {
            try await client.accessibilityTree(AccessibilityTreeRequest(), epoch: 1, display: Self.shown)
        }
    }

    // The host waits for the request's time and 15 seconds more.
    @Test func waitsForTheRequestsTimePlusAMargin() async throws {
        let answer = DispatchSemaphore(value: 0)
        let agent = try ScriptedAgent { id, _, _, _ in
            .held(ScriptedAgent.result(id, Self.tree([Self.element("kqzxw1", depth: 0)])), until: answer)
        }
        let clock = ManualClock()
        let client = try await agent.connect(replyTimeout: .milliseconds(500), clock: clock)

        let reading = Task {
            try await client.accessibilityTree(
                AccessibilityTreeRequest(timeout: .milliseconds(500)), epoch: 1, display: Self.shown)
        }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: .milliseconds(15_499))
        #expect(clock.sleepers == 1, "still waiting past the request's time")
        answer.signal()
        let tree = try await value(of: reading)

        #expect(tree.elements.count == 1)
        #expect(GuestAgentClient.accessibilityMargin == .seconds(15))
    }

    @Test func givesUpOnAnAgentThatDoesNotAnswerAfterTheMargin() async throws {
        let clock = ManualClock()
        let client = try await ScriptedAgent { _, _, _, _ in .silence }.connect(
            replyTimeout: .milliseconds(500), clock: clock)

        let acting = Task {
            try await client.act(ElementAction(ref: "kqzxw7", kind: .invoke, timeout: .milliseconds(500)), epoch: 1)
        }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: .milliseconds(500) + GuestAgentClient.accessibilityMargin - .milliseconds(1))
        #expect(clock.sleepers == 1, "not before the request's time and the margin")
        clock.advance(by: .milliseconds(1))
        await #expect {
            try await acting.value
        } throws: { error in
            if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
        }
    }
}
