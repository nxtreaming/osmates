import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesGuestAgent

// ADR-0249 point 5: a Windows desktop's windows and apps, which the client asks for only in the form the agent takes,
// and whose answers break the protocol when no Windows gives them (point 6).
@Suite(.timeLimit(.minutes(1))) struct GuestDesktopTests {
    typealias Frame = GuestWindowList.Frame

    // Answers each request of `method` with `answer` and its bytes; the params go to `params`.
    private func client(
        _ method: String, answering answer: Any, data: Data = Data(),
        params: (@Sendable ([String: Any]) -> Void)? = nil
    ) async throws -> GuestAgentClient {
        let json = try JSONSerialization.data(withJSONObject: answer)
        let agent = try ScriptedAgent { id, sent, given, _ in
            #expect(sent == method)
            params?(given)
            return .send([ScriptedAgent.result(id, (try? JSONSerialization.jsonObject(with: json)) ?? [:], data: data)])
        }
        return try #require(try await agent.connect() as? GuestAgentClient)
    }

    private func error(_ code: Int, _ message: String, details: [String: Any]? = nil) async throws
        -> GuestAgentClient
    {
        let json = try details.map { try JSONSerialization.data(withJSONObject: $0) }
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([
                ScriptedAgent.error(
                    id, code: code, message: message,
                    details: json.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
            ])
        }
        return try #require(try await agent.connect() as? GuestAgentClient)
    }

    private static func isViolation(_ error: any Error) -> Bool {
        if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
    }

    private static func isInvalid(_ error: any Error) -> Bool {
        if case .invalidGuestRequest = error as? ServiceError { true } else { false }
    }

    // MARK: - windows/watch

    @Test func watchesTheDesktopsWindows() async throws {
        let client = try await client("windows/watch", answering: AgentRepliesFuzz.desktopWindows()) { params in
            #expect(params["after"] as? Int == 6)
            #expect(params["waitMs"] as? Int == 5000)
            #expect(params.count == 2)
        }

        let list = try await client.watchWindows(after: 6, waiting: .seconds(5))

        #expect(list.generation == 7 && list.woke == .hook && list.foreground == 67890)
        #expect(list.workArea == Frame(left: 0, top: 0, right: 2944, bottom: 1824))
        #expect(list.windows.map(\.handle) == [131_330, 67890, 12345])
        let dialog = try #require(list.window(67890))
        #expect(dialog.kind == .owned && dialog.ownedBy == 12345 && dialog.title == "Save as")
        #expect(list.window(12345)?.enabled == false)
        #expect(client.isConnected)
    }

    @Test func watchesWithoutAGeneration() async throws {
        let client = try await client("windows/watch", answering: AgentRepliesFuzz.desktopWindows()) { params in
            #expect(params["after"] == nil)
            #expect(params["waitMs"] as? Int == 0)
        }
        _ = try await client.watchWindows(after: nil, waiting: .zero)
    }

    @Test func refusesAWaitPastTenSeconds() async throws {
        let client = try await client("windows/watch", answering: AgentRepliesFuzz.desktopWindows()) { _ in
            Issue.record("the request reached the agent")
        }
        await #expect {
            _ = try await client.watchWindows(after: nil, waiting: .seconds(11))
        } throws: { Self.isInvalid($0) }
        #expect(client.isConnected)
    }

    @Test(arguments: 0..<5)
    func endsTheConnectionOnAListNoWindowsGives(_ variant: Int) async throws {
        var list = AgentRepliesFuzz.desktopWindows()
        var windows = try #require(list["windows"] as? [[String: Any]])
        switch variant {
        case 0: list = AgentRepliesFuzz.desktopWindows(frame: ["left": 900, "top": 100, "right": 100, "bottom": 700])
        case 1: windows[0]["z"] = 1
        case 2: windows[0]["dpi"] = 500
        case 3: windows[0]["title"] = String(repeating: "a", count: 257)
        default: list["windows"] = Array(repeating: windows[0], count: 129)
        }
        if variant != 0 && variant != 4 {
            list["windows"] = windows
        }
        let client = try await client("windows/watch", answering: list)

        await #expect {
            _ = try await client.watchWindows(after: nil, waiting: .zero)
        } throws: { Self.isViolation($0) }
        #expect(!client.isConnected)
    }

    @Test func readsALockedScreen() async throws {
        let client = try await error(-32008, "the screen is locked", details: ["user": "ana", "locked": true])
        await #expect {
            _ = try await client.watchWindows(after: nil, waiting: .zero)
        } throws: { error in
            if case .guestScreenLocked(_, let user, _) = error as? ServiceError { user == "ana" } else { false }
        }
        #expect(client.isConnected)
    }

    @Test func readsAnAgentOutsideWindows() async throws {
        let client = try await error(-32007, "windows/watch is not available here")
        await #expect {
            _ = try await client.listApps(after: nil, waiting: .zero)
        } throws: { error in
            if case .guestFeatureUnavailable = error as? ServiceError { true } else { false }
        }
        #expect(client.isConnected)
    }

    // MARK: - windows/arrange and windows/act

    @Test func arrangesWindowsFrontToBack() async throws {
        let client = try await client("windows/arrange", answering: ["generation": 8]) { params in
            #expect(params["order"] as? [Int] == [67890, 12345])
        }
        #expect(try await client.arrangeWindows([67890, 12345]) == 8)
    }

    @Test(arguments: [[], [UInt64](1...129), [0], [5, 5]] as [[UInt64]])
    func refusesAnArrangementItCannotAsk(_ order: [UInt64]) async throws {
        let client = try await client("windows/arrange", answering: ["generation": 8]) { _ in
            Issue.record("the request reached the agent")
        }
        await #expect {
            _ = try await client.arrangeWindows(order)
        } throws: { Self.isInvalid($0) }
    }

    @Test(arguments: [
        (GuestWindowAction.focus, "focus"), (.minimize, "minimize"), (.restore, "restore"), (.maximize, "maximize"),
        (.close, "close"),
    ])
    func actsOnAWindow(action: GuestWindowAction, name: String) async throws {
        let client = try await client("windows/act", answering: ["done": true, "foreground": 12345]) { params in
            #expect(params["handle"] as? Int == 12345)
            #expect(params["action"] as? String == name)
            #expect(params["outer"] == nil)
        }
        #expect(try await client.act(on: 12345, action) == GuestWindowActResult(done: true, foreground: 12345))
    }

    @Test func placesAWindowByItsOuterFrame() async throws {
        let client = try await client("windows/act", answering: ["done": false, "foreground": 4]) { params in
            #expect(params["action"] as? String == "place")
            #expect(
                params["outer"] as? [String: Int] == ["left": 92, "top": 80, "right": 1308, "bottom": 908])
        }
        let result = try await client.act(on: 12345, .place(Frame(left: 92, top: 80, right: 1308, bottom: 908)))
        #expect(result == GuestWindowActResult(done: false, foreground: 4))
    }

    @Test func refusesAnActionItCannotAsk() async throws {
        let client = try await client("windows/act", answering: ["done": true, "foreground": 1]) { _ in
            Issue.record("the request reached the agent")
        }
        await #expect {
            _ = try await client.act(on: 0, .focus)
        } throws: { Self.isInvalid($0) }
        await #expect {
            _ = try await client.act(on: 1, .place(Frame(left: 0, top: 0, right: 40000, bottom: 10)))
        } throws: { Self.isInvalid($0) }
        await #expect {
            _ = try await client.act(on: 1, .place(Frame(left: 10, top: 0, right: 10, bottom: 10)))
        } throws: { Self.isInvalid($0) }
    }

    // MARK: - apps/list, apps/icon and apps/open

    @Test func listsTheStartMenusApps() async throws {
        let digest = String(repeating: "ab", count: 32)
        let client = try await client("apps/list", answering: AgentRepliesFuzz.desktopApps()) { params in
            #expect(params["after"] as? String == digest)
            #expect(params["waitMs"] as? Int == 10000)
        }
        let list = try await client.listApps(after: digest, waiting: .seconds(10))
        #expect(list.apps.map(\.name) == ["Notepad", "Paint"])
        #expect(list.apps.first?.id == AgentRepliesFuzz.notepad)
    }

    @Test func refusesAListItCannotAsk() async throws {
        let client = try await client("apps/list", answering: AgentRepliesFuzz.desktopApps()) { _ in
            Issue.record("the request reached the agent")
        }
        await #expect {
            _ = try await client.listApps(after: "not a digest", waiting: .zero)
        } throws: { Self.isInvalid($0) }
        await #expect {
            _ = try await client.listApps(after: nil, waiting: .seconds(11))
        } throws: { Self.isInvalid($0) }
    }

    @Test func endsTheConnectionOnAnAppListNoWindowsGives() async throws {
        var apps = AgentRepliesFuzz.desktopApps()
        apps["digest"] = "abc"
        let client = try await client("apps/list", answering: apps)
        await #expect {
            _ = try await client.listApps(after: nil, waiting: .zero)
        } throws: { Self.isViolation($0) }
        #expect(!client.isConnected)
    }

    @Test func readsAnIconBesideItsAnswer() async throws {
        let pixels = AgentRepliesFuzz.icon
        let answer: [String: Any] = ["width": 256, "height": 256, "icon": AgentRepliesFuzz.sha256(pixels)]
        let client = try await client("apps/icon", answering: answer, data: pixels) { params in
            #expect(params["id"] as? String == AgentRepliesFuzz.notepad)
            #expect(params["size"] as? Int == 256)
        }
        let icon = try await client.icon(ofApp: AgentRepliesFuzz.notepad)
        #expect(icon.width == 256 && icon.height == 256 && icon.pixels == pixels)
        #expect(icon.hash == AgentRepliesFuzz.sha256(pixels))
    }

    @Test(arguments: 0..<3)
    func endsTheConnectionOnAnIconThatIsNotItsPixels(_ variant: Int) async throws {
        var pixels = AgentRepliesFuzz.icon
        var answer: [String: Any] = ["width": 256, "height": 256, "icon": AgentRepliesFuzz.sha256(pixels)]
        switch variant {
        case 0: pixels.removeLast()
        case 1: pixels[7] = 0
        default: answer["width"] = 128
        }
        let client = try await client("apps/icon", answering: answer, data: pixels)
        await #expect {
            _ = try await client.icon(ofApp: AgentRepliesFuzz.notepad)
        } throws: { Self.isViolation($0) }
        #expect(!client.isConnected)
    }

    @Test func opensAnApp() async throws {
        let client = try await client("apps/open", answering: [String: Any]()) { params in
            #expect(params as? [String: String] == ["id": AgentRepliesFuzz.notepad])
        }
        try await client.openApp(AgentRepliesFuzz.notepad)
    }

    @Test func readsAnAppThatIsNotInTheList() async throws {
        let client = try await error(-32602, "no app Contoso.App in the apps folder")
        await #expect {
            try await client.openApp("Contoso.App")
        } throws: { error in
            if case .guestRequestFailed = error as? ServiceError { true } else { false }
        }
        #expect(client.isConnected)
    }

    @Test func refusesAnAppIDItCannotAsk() async throws {
        let client = try await client("apps/open", answering: [String: Any]()) { _ in
            Issue.record("the request reached the agent")
        }
        for id in ["", String(repeating: "a", count: 513)] {
            await #expect {
                try await client.openApp(id)
            } throws: { Self.isInvalid($0) }
            await #expect {
                _ = try await client.icon(ofApp: id)
            } throws: { Self.isInvalid($0) }
        }
    }
}
