import Foundation
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// Which host shows which guest window and how (ADR-0249 points 8, 9 and 13): the specs each host gets, launchers and
// their sessions, the guest's own foreground, and when frames go.
@Suite struct AppsOnlyWindowsTests {
    typealias Frame = GuestWindowList.Frame
    typealias Tests = AppsOnlyStateTests

    static func spec(_ effects: [AppsOnlyState.Effect], _ id: UInt64, of host: AppsOnlyState.Host = .worker)
        -> AppWindowSpec?
    {
        Tests.specs(effects, of: host)?.first { $0.id == id }
    }

    // MARK: - Specs

    // Dialogs are popups owned by a window, which take keys; drop-downs are tool windows, menus and tooltips, which never
    // become key; a tooltip passes the pointer through; a disabled window takes no keys.
    @Test func eachKindTakesKeysAndListsAsWindowsDoes() {
        let shown = Frame(left: 300, top: 200, right: 700, bottom: 500)
        var disabled = Tests.window(6, z: 5)
        disabled.enabled = false
        let effects = Tests.on([
            Tests.window(1, z: 0, frame: shown, kind: .popup, ownedBy: 2),
            Tests.window(2, z: 1),
            Tests.window(3, z: 2, frame: shown, kind: .tool),
            Tests.window(4, z: 3, frame: shown, kind: .menu),
            Tests.window(5, z: 4, frame: shown, kind: .tip),
            disabled,
        ]).effects
        let specs = Tests.specs(effects) ?? []
        #expect(specs.map(\.id) == [1, 2, 3, 4, 5, 6])
        #expect(specs.map(\.order) == [0, 1, 2, 3, 4, 5])
        #expect(specs.map(\.canBecomeKey) == [true, true, false, false, false, false])
        #expect(specs.map(\.listed) == [false, true, false, false, false, true])
        #expect(specs.map(\.ignoresInput) == [false, false, false, false, true, false])
        #expect(specs.map(\.ownedBy) == [2, 0, 0, 0, 0, 0])
        #expect(specs[3].cornerRadius == 4, "a menu's corners are small")
    }

    // Only the part on the display and in the screen's visible frame shows, never over the taskbar's place past it,
    // with the content at its place in what shows.
    @Test func cutsAWindowToTheDisplayAndTheVisibleFrame() {
        let effects = Tests.on([Tests.window(1, z: 0, frame: Frame(left: -100, top: 1700, right: 500, bottom: 2100))])
            .effects
        let spec = Self.spec(effects, 1)
        #expect(spec?.frame == MacRect(x: 0, y: 0, width: 253.5, height: 62))
        #expect(spec?.crop == DisplayRect(x: 0, y: 1700, width: 500, height: 124))
        #expect(spec?.content == MacRect(x: 0, y: 0, width: 250, height: 62))
    }

    // A window past the right edge keeps its left border, and one wholly over the taskbar has no Mac window.
    @Test func cutsAtTheRightEdgeAndLeavesOutWhatIsPastTheVisibleFrame() {
        let effects = Tests.on([
            Tests.window(1, z: 0, frame: Frame(left: 2600, top: 1600, right: 3200, bottom: 1900)),
            Tests.window(2, z: 1, frame: Frame(left: 100, top: 1840, right: 400, bottom: 1900)),
        ]).effects
        let spec = Self.spec(effects, 1)
        #expect(spec?.frame == MacRect(x: 1296.5, y: 0, width: 175.5, height: 112))
        #expect(spec?.crop == DisplayRect(x: 2600, y: 1600, width: 344, height: 224))
        #expect(spec?.content == MacRect(x: 3.5, y: 0, width: 172, height: 112))
        #expect(Tests.specs(effects)?.map(\.id) == [1])
    }

    // A cut window the Mac moves moves whole; one it resizes, as window tiling does, keeps what was cut off past a side
    // still at the edge, so the next list shows what the Mac showed.
    @Test func aCutWindowsNewFrameGoesToTheGuestAsTheMacShowedIt() throws {
        var (state, effects) = Tests.on([
            Tests.window(1, z: 0, frame: Frame(left: 2600, top: 1600, right: 3200, bottom: 1900))
        ])
        let before = try #require(Self.spec(effects, 1))
        _ = state.hostReported(.worker, [AppWindowReport(id: 1, windowNumber: 11)], at: Tests.at(20))
        var moved = before.frame
        moved.x -= 296.5
        #expect(
            state.hostReported(.worker, [AppWindowReport(id: 1, windowNumber: 11, frame: moved)], at: Tests.at(30)) == [
                .act(1, .place(Frame(left: 2000, top: 1600, right: 2614, bottom: 1907)))
            ])
        let after = state.listed(
            FakeGuestDesktop.list(
                [Tests.window(1, z: 0, frame: Frame(left: 2007, top: 1600, right: 2607, bottom: 1900))], generation: 2),
            at: Tests.at(40))
        #expect(Self.spec(after, 1)?.frame == MacRect(x: 1000, y: 0, width: 307, height: 112), "whole now")
        let tiled = MacRect(x: 0, y: 0, width: 736, height: 912)
        #expect(
            state.hostReported(.worker, [AppWindowReport(id: 1, windowNumber: 11, frame: tiled)], at: Tests.at(50)) == [
                .act(1, .place(Frame(left: 0, top: 0, right: 1472, bottom: 1907)))
            ], "the bottom border stays past the visible frame")
        let filled = state.listed(
            FakeGuestDesktop.list(
                [Tests.window(1, z: 0, frame: Frame(left: 7, top: 0, right: 1465, bottom: 1900))], generation: 3),
            at: Tests.at(60))
        #expect(Self.spec(filled, 1)?.frame == tiled)
    }

    // A window minimised in the guest keeps the frame it last had, and one never seen elsewhere sits in the middle.
    @Test func aMinimisedWindowKeepsItsLastFrame() {
        var (state, first) = Tests.on([Tests.window(1, z: 0)])
        let before = Self.spec(first, 1)
        let hidden = Frame(left: -32000, top: -32000, right: -31840, bottom: -31972)
        let effects = state.listed(
            FakeGuestDesktop.list(
                [
                    Tests.window(1, z: 0, frame: hidden, state: .minimized),
                    Tests.window(2, z: 1, frame: hidden, state: .minimized),
                ], generation: 2), at: Tests.at(20))
        let minimised = Self.spec(effects, 1)
        #expect(minimised?.minimized == true)
        #expect(minimised?.frame == before?.frame && minimised?.crop == before?.crop)
        #expect(Self.spec(effects, 2)?.frame == MacRect(x: 368, y: 192, width: 736, height: 480))
        #expect(effects.last == .frames(false), "no window shows")
    }

    // MARK: - Launchers (ADR-0249 point 13)

    // An app with a launcher waits for its session up to 2 s, then stays in the worker; once its session comes, its
    // windows go there, and a dialog of another program goes with the window that owns it.
    @Test func windowsWaitForTheirLauncher() {
        var (state, _) = Tests.on([
            Tests.window(1, z: 1, app: "Paint"), Tests.window(2, z: 0, ownedBy: 1, app: "Picker"),
        ])
        let asked = state.launchersChanged(["Paint"], at: Tests.at(100))
        #expect(asked == [.openLauncher(app: "Paint"), .windows(.worker, []), .frames(false)])
        #expect(state.nextDeadline == Tests.at(2_100))
        #expect(state.tick(at: Tests.at(2_000)).isEmpty)
        let fellBack = state.tick(at: Tests.at(2_100))
        #expect(Tests.specs(fellBack)?.map(\.id) == [2, 1])
        let connected = state.sessionConnected(app: "Paint", at: Tests.at(3_000))
        #expect(connected.first == .windows(.worker, []))
        #expect(Tests.specs(connected, of: .launcher(app: "Paint"))?.map(\.id) == [2, 1])
        #expect(state.sessions == ["Paint"])
    }

    // osmatesd could not open the launcher: the worker keeps the windows at once.
    @Test func aLauncherThatDidNotOpen() {
        var (state, _) = Tests.on([Tests.window(1, z: 0, app: "Paint")])
        _ = state.launchersChanged(["Paint"], at: Tests.at(100))
        #expect(Tests.specs(state.launcherFailed(app: "Paint", at: Tests.at(200)))?.map(\.id) == [1])
    }

    // A session ends 2 s after its app's last window closed, not while its app has yet to show one.
    @Test func aSessionEndsTwoSecondsAfterItsLastWindow() {
        var (state, _) = Tests.on([])
        _ = state.launchersChanged(["Paint"], at: Tests.at(20))
        _ = state.sessionConnected(app: "Paint", at: Tests.at(30))
        #expect(state.tick(at: Tests.at(5_000)).isEmpty, "the app has not shown a window yet")
        _ = state.listed(
            FakeGuestDesktop.list([Tests.window(1, z: 0, app: "Paint")], generation: 2), at: Tests.at(6_000))
        let gone = state.listed(FakeGuestDesktop.list([], generation: 3), at: Tests.at(7_000))
        #expect(gone.contains(.windows(.launcher(app: "Paint"), [])))
        #expect(state.nextDeadline == Tests.at(9_000))
        #expect(state.tick(at: Tests.at(8_999)).isEmpty)
        #expect(state.tick(at: Tests.at(9_000)) == [.endHost(.launcher(app: "Paint"), reason: nil)])
        #expect(state.sessions.isEmpty)
    }

    // A launcher's Quit closes its app's main windows, which lets the app ask to save, and ends once they are gone.
    @Test func quittingALauncherClosesItsMainWindows() {
        var (state, _) = Tests.on([
            Tests.window(1, z: 1, app: "Paint"), Tests.window(2, z: 0, kind: .owned, ownedBy: 1, app: "Paint"),
        ])
        _ = state.launchersChanged(["Paint"], at: Tests.at(20))
        _ = state.sessionConnected(app: "Paint", at: Tests.at(30))
        #expect(state.quitApp(.launcher(app: "Paint"), at: Tests.at(40)) == [.act(1, .close)])
        #expect(state.quitApp(.worker, at: Tests.at(50)).isEmpty)
        let ended = state.listed(FakeGuestDesktop.list([], generation: 2), at: Tests.at(60))
        #expect(ended.contains(.endHost(.launcher(app: "Paint"), reason: nil)))
    }

    // MARK: - The guest's own foreground (ADR-0249 point 9)

    @Test func aWindowTheGuestRaisesComesToTheFront() {
        var (state, _) = Tests.on([Tests.window(1, z: 0)])
        _ = state.hostActive(.worker, true)
        let opened = state.listed(
            FakeGuestDesktop.list([Tests.window(2, z: 0), Tests.window(1, z: 1)], generation: 2), at: Tests.at(20))
        #expect(Self.spec(opened, 2)?.front == true)
        #expect(Self.spec(opened, 1)?.front == false)
        #expect(!opened.contains(.attention(.worker)), "the worker is the active app")
        let next = state.listed(
            FakeGuestDesktop.list([Tests.window(2, z: 0), Tests.window(1, z: 1)], generation: 3), at: Tests.at(30))
        #expect(Self.spec(next, 2)?.front == false, "once")
    }

    @Test func anotherAppBeingActiveBouncesTheDockTile() {
        var (state, _) = Tests.on([Tests.window(1, z: 0)])
        let opened = state.listed(
            FakeGuestDesktop.list([Tests.window(2, z: 0), Tests.window(1, z: 1)], generation: 2), at: Tests.at(20))
        #expect(opened.contains(.attention(.worker)))
    }

    // The active launcher activates the worker itself, in one step.
    @Test func theActiveHostActivatesTheRaisedWindowsHost() {
        var (state, _) = Tests.on([Tests.window(1, z: 0, app: "Paint")])
        _ = state.launchersChanged(["Paint"], at: Tests.at(20))
        _ = state.sessionConnected(app: "Paint", at: Tests.at(30))
        _ = state.hostActive(.launcher(app: "Paint"), true)
        let raised = state.listed(
            FakeGuestDesktop.list(
                [Tests.window(2, z: 0, process: 900), Tests.window(1, z: 1, app: "Paint")], generation: 2),
            at: Tests.at(40))
        #expect(raised.contains(.yield(.launcher(app: "Paint"), to: .worker)))
        #expect(!raised.contains(.activate(.worker)))
        #expect(!raised.contains(.attention(.worker)))
    }

    // The person's own click or a focus the worker asked for moves nothing.
    @Test func theKeyWindowsForegroundIsNotTheGuests() {
        var (state, _) = Tests.on([Tests.window(1, z: 0), Tests.window(2, z: 1)])
        _ = state.hostReported(
            .worker, [AppWindowReport(id: 1, windowNumber: 11), AppWindowReport(id: 2, windowNumber: 12, isKey: true)],
            at: Tests.at(20))
        let clicked = state.listed(
            FakeGuestDesktop.list([Tests.window(2, z: 0), Tests.window(1, z: 1)], generation: 2), at: Tests.at(30))
        #expect(Self.spec(clicked, 2)?.front != true)
        #expect(!clicked.contains(.attention(.worker)))
    }

    // MARK: - Frames (ADR-0249 point 7)

    @Test func framesGoWhileAnAppWindowShows() {
        var (state, _) = Tests.on([Tests.window(1, z: 0)])
        #expect(
            state.hostReported(.worker, [AppWindowReport(id: 1, windowNumber: 11, isVisible: false)], at: Tests.at(20))
                == [.frames(false)])
        #expect(
            state.hostReported(.worker, [AppWindowReport(id: 1, windowNumber: 11)], at: Tests.at(30)) == [.frames(true)]
        )
    }

    // A window the guest restores while its host still has it minimised has frames waiting as the Mac shows it.
    @Test func framesGoOnceTheGuestRestoresAWindowItsHostHasMinimised() {
        let hidden = Frame(left: -32000, top: -32000, right: -31840, bottom: -31972)
        var (state, _) = Tests.on([Tests.window(1, z: 0, frame: hidden, state: .minimized)])
        _ = state.hostReported(
            .worker, [AppWindowReport(id: 1, windowNumber: 11, isMiniaturized: true, isVisible: false)],
            at: Tests.at(20))
        #expect(!state.framesOn)
        let restored = state.listed(FakeGuestDesktop.list([Tests.window(1, z: 0)], generation: 2), at: Tests.at(30))
        #expect(restored.contains(.frames(true)))
    }
}
