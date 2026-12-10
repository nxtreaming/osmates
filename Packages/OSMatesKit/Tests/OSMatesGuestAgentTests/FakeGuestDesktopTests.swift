import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// The fake agent's desktop, which tests of the apps-only view drive as a Windows guest would answer (ADR-0249).
@Suite(.timeLimit(.minutes(1))) struct FakeGuestDesktopTests {
    let agent = FakeGuestAgent()

    static func isUnavailable(_ error: any Error) -> Bool {
        if case .guestFeatureUnavailable = error as? ServiceError { true } else { false }
    }

    @Test func answersAsAnAgentOutsideWindowsUntilATestGivesAList() async throws {
        await #expect { _ = try await agent.watchWindows(after: nil, waiting: .zero) } throws: {
            Self.isUnavailable($0)
        }
        await #expect { _ = try await agent.listApps(after: nil, waiting: .zero) } throws: { Self.isUnavailable($0) }
        await #expect { _ = try await agent.arrangeWindows([1]) } throws: { Self.isUnavailable($0) }
    }

    @Test func parksAWatchUntilTheWindowsChange() async throws {
        agent.desktop.windows = FakeGuestDesktop.list([FakeGuestDesktop.window(1, z: 0)], generation: 3)
        #expect(try await agent.watchWindows(after: nil, waiting: .seconds(5)).generation == 3)
        let timedOut = try await agent.watchWindows(after: 3, waiting: .milliseconds(20))
        #expect(timedOut.generation == 3 && timedOut.woke == .time)

        let desktop = agent.desktop
        async let changed = agent.watchWindows(after: 3, waiting: .seconds(10))
        try await Task.sleep(for: .milliseconds(20))
        desktop.update { $0.windows.append(FakeGuestDesktop.window(2, z: 1)) }
        let list = try await changed
        #expect(list.generation == 4 && list.windows.map(\.handle) == [1, 2])
        #expect(agent.desktop.watches == [nil, 3, 3])
    }

    @Test func arrangesAndActsAsWindowsWould() async throws {
        agent.desktop.windows = FakeGuestDesktop.list([
            FakeGuestDesktop.window(1, z: 0), FakeGuestDesktop.window(2, z: 2), FakeGuestDesktop.window(3, z: 5),
        ])
        #expect(try await agent.arrangeWindows([3, 1]) == 2)
        #expect(agent.desktop.windows?.windows.map(\.handle) == [3, 2, 1])
        #expect(agent.desktop.arrangements == [[3, 1]])

        #expect(try await agent.act(on: 2, .focus) == GuestWindowActResult(done: true, foreground: 2))
        agent.desktop.refusesFocus = true
        #expect(try await agent.act(on: 1, .focus) == GuestWindowActResult(done: false, foreground: 2))
        let outer = GuestWindowList.Frame(left: 0, top: 0, right: 814, bottom: 607)
        #expect(try await agent.act(on: 1, .place(outer)).done)
        #expect(
            agent.desktop.windows?.window(1)?.frame == GuestWindowList.Frame(left: 7, top: 0, right: 807, bottom: 600))
        #expect(try await agent.act(on: 3, .close).done)
        let gone = try await agent.act(on: 3, .minimize)
        #expect(!gone.done, "a window that left the list")
        #expect(agent.desktop.windows?.windows.map(\.handle) == [2, 1])
        #expect(agent.answered.filter { $0.hasPrefix("windows/") }.count == 6)
    }

    @Test func listsOpensAndDrawsApps() async throws {
        let icon = FakeGuestDesktop.icon()
        let notepad = GuestApp(id: "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App", name: "Notepad", icon: icon.hash)
        agent.desktop.apps = FakeGuestDesktop.apps([notepad])
        agent.desktop.icons = [notepad.id: icon]
        let apps = try await agent.listApps(after: nil, waiting: .zero)
        try apps.validate()
        #expect(apps.apps == [notepad])
        #expect(try await agent.icon(ofApp: notepad.id) == icon)
        try await agent.openApp(notepad.id)
        #expect(agent.desktop.opened == [notepad.id])
        await #expect(throws: ServiceError.self) { try await agent.openApp("Contoso.App") }
        await #expect(throws: ServiceError.self) { _ = try await agent.icon(ofApp: "Contoso.App") }
    }

    @Test func aLockedScreenEndsEveryRequest() async throws {
        agent.desktop.windows = FakeGuestDesktop.list([FakeGuestDesktop.window(1, z: 0)])
        agent.desktop.failure = .guestScreenLocked(machine: nil, user: "ana")
        await #expect(throws: ServiceError.self) { _ = try await agent.watchWindows(after: nil, waiting: .zero) }
        await #expect(throws: ServiceError.self) { _ = try await agent.act(on: 1, .focus) }
        agent.desktop.failure = nil
        #expect(try await agent.act(on: 1, .focus).done)
    }
}
