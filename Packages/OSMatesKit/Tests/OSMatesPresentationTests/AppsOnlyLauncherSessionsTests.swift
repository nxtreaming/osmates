import Foundation
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// A launcher's session as the worker takes it, the Dock menu's Open App, and the clipboard's key window across hosts
// (ADR-0249 points 11 and 13).
@Suite struct AppsOnlyLauncherSessionsTests {
    typealias Tests = AppsOnlyStateTests
    static let paint = AppsOnlyState.Host.launcher(app: "Paint")

    @Test func aHelloOfAnotherBuildOrAppIsRefused() {
        #expect(AppsOnlyState.helloRefusal(build: "b1", app: "Paint", workerBuild: "b1", endpointApp: "Paint") == nil)
        #expect(AppsOnlyState.helloRefusal(build: "b0", app: "Paint", workerBuild: "b1", endpointApp: "Paint") != nil)
        #expect(AppsOnlyState.helloRefusal(build: "b1", app: "Notepad", workerBuild: "b1", endpointApp: "Paint") != nil)
        #expect(AppsOnlyState.helloRefusal(build: "b1", app: nil, workerBuild: "b1", endpointApp: "Paint") != nil)
    }

    // A launcher opened anew takes over its app: the new session gets every window, even those the old one had.
    @Test func aNewSessionOfTheAppGetsEveryWindowAgain() {
        var (state, _) = Tests.on([Tests.window(1, z: 0, app: "Paint")])
        _ = state.launchersChanged(["Paint"], at: Tests.at(20))
        let first = state.sessionConnected(app: "Paint", at: Tests.at(30))
        #expect(Tests.specs(first, of: Self.paint)?.map(\.id) == [1])
        _ = state.hostReported(Self.paint, [AppWindowReport(id: 1, windowNumber: 11, isKey: true)], at: Tests.at(40))
        #expect(state.appWindowIsKey)
        let again = state.sessionConnected(app: "Paint", at: Tests.at(50))
        #expect(Tests.specs(again, of: Self.paint)?.map(\.id) == [1])
        #expect(!state.appWindowIsKey, "the new session has said nothing of its windows yet")
        #expect(state.sessions == ["Paint"])
    }

    // A session that comes while the view is off ends at once.
    @Test func aSessionWhileOffEnds() {
        var state = AppsOnlyState()
        #expect(state.sessionConnected(app: "Paint", at: Tests.at(0)) == [.endHost(Self.paint, reason: nil)])
    }

    // MARK: - Open App (ADR-0249 point 2)

    @Test func openAppOpensAnAppWithoutWindows() {
        var (state, _) = Tests.on([Tests.window(1, z: 0)])
        #expect(state.openApp("Paint", at: Tests.at(20)) == [.openApp("Paint")])
        var off = AppsOnlyState()
        #expect(off.openApp("Paint", at: Tests.at(20)).isEmpty)
    }

    // Its windows come to the front of their host, which activates, or which the worker activates.
    @Test func openAppBringsItsWindowsForward() {
        var (state, _) = Tests.on([Tests.window(1, z: 0), Tests.window(2, z: 1, app: "Paint")])
        let effects = state.openApp("Paint", at: Tests.at(20))
        #expect(AppsOnlyWindowsTests.spec(effects, 2)?.front == true)
        #expect(AppsOnlyWindowsTests.spec(effects, 1)?.front != true)
        #expect(effects.last == .activate(.worker))
        _ = state.launchersChanged(["Paint"], at: Tests.at(30))
        _ = state.sessionConnected(app: "Paint", at: Tests.at(40))
        let launched = state.openApp("Paint", at: Tests.at(50))
        #expect(launched.last == .yield(.worker, to: Self.paint))
        #expect(!launched.contains(.activate(Self.paint)), "the worker activates it, so nothing races")
    }

    // Only minimised windows: the main one is restored and focused, which brings it forward.
    @Test func openAppRestoresAMinimisedApp() {
        let hidden = GuestWindowList.Frame(left: -32000, top: -32000, right: -31840, bottom: -31972)
        var (state, _) = Tests.on([
            Tests.window(1, z: 0), Tests.window(2, z: 1, frame: hidden, state: .minimized, app: "Paint"),
        ])
        #expect(state.openApp("Paint", at: Tests.at(20)) == [.act(2, .restore), .act(2, .focus)])
    }

    // MARK: - The clipboard (ADR-0249 point 11)

    // Any host's key window counts, and a host that ends takes its key window with it.
    @Test func anAppWindowOfAnyHostIsKey() {
        var (state, _) = Tests.on([Tests.window(1, z: 0), Tests.window(2, z: 1, app: "Paint")])
        _ = state.launchersChanged(["Paint"], at: Tests.at(20))
        _ = state.sessionConnected(app: "Paint", at: Tests.at(30))
        #expect(!state.appWindowIsKey)
        _ = state.hostReported(Self.paint, [AppWindowReport(id: 2, windowNumber: 12, isKey: true)], at: Tests.at(40))
        #expect(state.appWindowIsKey)
        _ = state.hostReported(.worker, [AppWindowReport(id: 1, windowNumber: 11)], at: Tests.at(50))
        #expect(state.appWindowIsKey, "the launcher's window is still key")
        _ = state.sessionEnded(app: "Paint", at: Tests.at(60))
        #expect(!state.appWindowIsKey)
        _ = state.hostReported(.worker, [AppWindowReport(id: 1, windowNumber: 11, isKey: true)], at: Tests.at(70))
        #expect(state.appWindowIsKey)
        _ = state.leave()
        #expect(!state.appWindowIsKey)
    }

    // A paste focuses the key window first when keys would not reach it, never an elevated one.
    @Test func aPasteFocusesTheKeyWindowFirst() {
        var (state, _) = Tests.on([Tests.window(1, z: 0), Tests.window(2, z: 1, process: 900)])
        #expect(state.pasteFocus == nil, "no window is key")
        _ = state.hostReported(
            .worker, [AppWindowReport(id: 1, windowNumber: 11), AppWindowReport(id: 2, windowNumber: 12, isKey: true)],
            at: Tests.at(20))
        #expect(state.pasteFocus == 2)
        _ = state.acted(on: 2, .focus, GuestWindowActResult(done: true, foreground: 2))
        #expect(state.pasteFocus == nil, "keys reach it now")
        var (elevated, _) = Tests.on([
            Tests.window(1, z: 0),
            FakeGuestDesktop.window(2, z: 1, process: 900, elevated: true),
        ])
        _ = elevated.hostReported(.worker, [AppWindowReport(id: 2, windowNumber: 12, isKey: true)], at: Tests.at(20))
        #expect(elevated.pasteFocus == nil)
    }
}
