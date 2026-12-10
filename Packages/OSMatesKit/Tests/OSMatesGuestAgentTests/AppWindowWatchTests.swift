#if DEBUG
    import Foundation
    import OSMatesApplication
    import OSMatesDomain
    import Testing

    @testable import OSMatesGuestAgent

    // ADR-0202: the app window spike's watch of a Windows app's windows, which a Debug worker calls on the client.
    @Suite(.timeLimit(.minutes(1))) struct AppWindowWatchTests {
        private func client(answering list: [String: Any], params: (@Sendable ([String: Any]) -> Void)? = nil)
            async throws
            -> GuestAgentClient
        {
            let json = try JSONSerialization.data(withJSONObject: list)
            let agent = try ScriptedAgent { id, method, sent, _ in
                #expect(method == "windows/watch")
                params?(sent)
                return .send([ScriptedAgent.result(id, (try? JSONSerialization.jsonObject(with: json)) ?? [:])])
            }
            return try #require(try await agent.connect() as? GuestAgentClient)
        }

        @Test func watchesWindows() async throws {
            let client = try await client(answering: AgentRepliesFuzz.appWindows()) { params in
                #expect(params["process"] as? String == "Notepad.exe")
                #expect(params["pid"] == nil)
                #expect(params["after"] as? Int == 6)
                #expect(params["waitMs"] as? Int == 5000)
            }

            let list = try await client.watchWindows(of: .image("Notepad.exe"), after: 6, waiting: .seconds(5))

            #expect(list.generation == 7)
            #expect(list.woke == .hook)
            #expect(list.display == AppWindowList.Display(x: 0, y: 0, width: 2880, height: 1800, dpi: 192))
            #expect(list.foreground == 66050)
            let main = try #require(list.main)
            #expect(main.frame == AppWindowList.Frame(left: 412, top: 220, right: 2012, bottom: 1420))
            #expect(main.title == "Untitled - Notepad")
            #expect(main.kind == .main && main.state == .normal && main.monitor == .gpu)
            #expect(list.above.map(\.app) == ["powershell.exe"])
            #expect(client.isConnected)
        }

        @Test func watchesAProcessWithoutAGeneration() async throws {
            let client = try await client(answering: AgentRepliesFuzz.appWindows()) { params in
                #expect(params["pid"] as? Int == 4120)
                #expect(params["process"] == nil)
                #expect(params["after"] == nil)
                #expect(params["waitMs"] as? Int == 0)
            }

            _ = try await client.watchWindows(of: .process(4120), after: nil, waiting: .zero)
        }

        // A path, an empty name or a wait past 10 seconds never reaches the guest.
        @Test(arguments: [
            (AppWindowApp.image("C:\\Windows\\notepad.exe"), Duration.zero), (.image(""), .zero),
            (.image("Notepad.exe"), .seconds(11)),
        ])
        func refusesAWatchItCannotAsk(app: AppWindowApp, wait: Duration) async throws {
            let client = try await client(answering: AgentRepliesFuzz.appWindows()) { _ in
                Issue.record("the request reached the agent")
            }

            await #expect {
                _ = try await client.watchWindows(of: app, after: nil, waiting: wait)
            } throws: { error in
                if case .invalidGuestRequest = error as? ServiceError { true } else { false }
            }
            #expect(client.isConnected)
        }

        // Only what no Windows gives breaks the protocol.
        @Test(arguments: 0..<6)
        func refusesMalformedWindowLists(variant number: Int) async throws {
            var list = AgentRepliesFuzz.appWindows()
            switch number {
            case 0: list = AgentRepliesFuzz.appWindows(frame: ["left": 900, "top": 100, "right": 100, "bottom": 700])
            case 1: list = AgentRepliesFuzz.appWindows(frame: ["left": 0, "top": 0, "right": 40000, "bottom": 700])
            case 2:
                var windows = try #require(list["windows"] as? [[String: Any]])
                windows[0]["dpi"] = 500
                list["windows"] = windows
            case 3:
                let window = try #require((list["windows"] as? [[String: Any]])?.first)
                list["windows"] = Array(repeating: window, count: 65)
            case 4: list["display"] = ["x": 0, "y": 0, "width": Int.max, "height": 1800, "dpi": 192]
            default:
                var windows = try #require(list["windows"] as? [[String: Any]])
                windows[0]["title"] = String(repeating: "a", count: 257)
                list["windows"] = windows
            }
            let client = try await client(answering: list)

            await #expect {
                _ = try await client.watchWindows(of: .image("Notepad.exe"), after: nil, waiting: .zero)
            } throws: { error in
                if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
            }
            #expect(!client.isConnected)
        }

        // A window partly or wholly off the display, or one of another monitor, is a PC's normal answer.
        @Test func takesWindowsOffTheDisplay() async throws {
            var list = AgentRepliesFuzz.appWindows(frame: [
                "left": -32000, "top": -32000, "right": -31840, "bottom": -31972,
            ])
            var windows = try #require(list["windows"] as? [[String: Any]])
            windows[0]["state"] = "minimized"
            windows[0]["monitor"] = "other"
            list["windows"] = windows
            let client = try await client(answering: list)

            let watched = try await client.watchWindows(of: .image("Notepad.exe"), after: nil, waiting: .zero)

            let main = try #require(watched.main)
            #expect(watched.placement(of: main.frame, displayWidth: 2880, displayHeight: 1800) == .offDisplay)
            #expect(client.isConnected)
        }
    }
#endif
