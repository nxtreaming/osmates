import Foundation
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// The person's pointer and keys in the app windows, the Mac's order going to the guest, and what the Mac does to a
// window itself (ADR-0249 points 9, 10 and 11).
@Suite struct AppsOnlyInputTests {
    typealias Frame = GuestWindowList.Frame
    typealias Tests = AppsOnlyStateTests
    typealias Pointer = AppsOnlyState.PointerEvent

    // Window 2, another program's, covers the top left of window 1.
    static func covered() -> AppsOnlyState {
        var state = Tests.on([
            Tests.window(2, z: 0, process: 900, frame: Frame(left: 100, top: 100, right: 500, bottom: 500)),
            Tests.window(1, z: 1),
        ]).state
        _ = state.hostReported(
            .worker, [AppWindowReport(id: 1, windowNumber: 11), AppWindowReport(id: 2, windowNumber: 12)],
            at: Tests.at(20))
        return state
    }

    // MARK: - The pointer

    // Through the desktop's layout: guest pixel (x, y) is the Mac point (x / 2, 912 - y / 2).
    @Test func mapsThePointerToTheDisplay() {
        var (state, _) = Tests.on([Tests.window(1, z: 0)])
        let at = MacPoint(x: 150, y: 700)
        let point = DisplayPoint(x: 300, y: 424)
        #expect(
            state.pointer(.worker, Pointer(kind: .move, location: at, window: 1), at: Tests.at(20)) == [
                .pointer(.move(point))
            ])
        #expect(
            state.pointer(.worker, Pointer(kind: .down, button: 0, location: at, window: 1), at: Tests.at(30)) == [
                .personUsed, .pointer(.press(.left, point)),
            ])
        let past = MacPoint(x: 2000, y: 700)
        #expect(
            state.pointer(.worker, Pointer(kind: .drag, button: 0, location: past, window: 1), at: Tests.at(40)) == [
                .pointer(.move(DisplayPoint(x: 4000, y: 424)))
            ], "the display's input takes it to the edge")
        #expect(
            state.pointer(.worker, Pointer(kind: .up, button: 0, location: past, window: 1), at: Tests.at(50)) == [
                .pointer(.release(.left, DisplayPoint(x: 4000, y: 424)))
            ])
        #expect(
            state.pointer(
                .worker, Pointer(kind: .scroll, location: at, deltaY: 3, isPrecise: true, begins: true, window: 1),
                at: Tests.at(60)) == [
                    .pointer(.scroll(deltaX: 0, deltaY: 3, isPrecise: true, begins: true, pixelsPerPoint: 2, at: point))
                ])
        #expect(
            state.pointer(
                .worker, Pointer(kind: .magnify, location: at, deltaX: 0.1, ends: true, window: 1), at: Tests.at(70))
                == [.pointer(.pinch(magnification: 0.1, begins: false, ends: true, at: point))])
        #expect(
            state.pointer(.worker, Pointer(kind: .down, button: 9, location: at, window: 1), at: Tests.at(80)).isEmpty,
            "no such button")
        #expect(
            state.pointer(.launcher(app: "Paint"), Pointer(kind: .move, location: at, window: 1), at: Tests.at(90))
                .isEmpty)
    }

    // A press on a covered point waits for the Mac's order to reach the guest, with what follows it.
    @Test func aCoveredPressWaitsForTheArrangement() {
        var state = Self.covered()
        let at = MacPoint(x: 150, y: 762)
        let point = DisplayPoint(x: 300, y: 300)
        #expect(
            state.pointer(.worker, Pointer(kind: .down, button: 0, location: at, window: 1), at: Tests.at(30)) == [
                .personUsed, .readMacOrder,
            ])
        #expect(
            state.pointer(.worker, Pointer(kind: .drag, button: 0, location: at, window: 1), at: Tests.at(40)).isEmpty)
        #expect(state.macOrder([11, 99, 12], at: Tests.at(41)) == [.arrange([1, 2])])
        #expect(state.macOrder([11, 12], at: Tests.at(42)).isEmpty, "one on its way")
        #expect(
            state.arranged(generation: 2, at: Tests.at(60)) == [
                .pointer(.press(.left, point)), .pointer(.move(point)),
            ])
        #expect(state.macOrder([11, 12], at: Tests.at(70)).isEmpty, "the guest's list after it has yet to come")
        _ = state.listed(
            FakeGuestDesktop.list(
                [
                    Tests.window(1, z: 0),
                    Tests.window(2, z: 1, process: 900, frame: Frame(left: 100, top: 100, right: 500, bottom: 500)),
                ], generation: 2), at: Tests.at(80))
        #expect(state.macOrder([11, 12], at: Tests.at(90)).isEmpty, "the guest has the Mac's order")
    }

    // At most 250 ms, and at once when the order needs no change.
    @Test func aCoveredPressGoesAfterAQuarterSecond() {
        var state = Self.covered()
        let at = MacPoint(x: 150, y: 762)
        _ = state.pointer(.worker, Pointer(kind: .down, button: 0, location: at, window: 1), at: Tests.at(30))
        #expect(state.nextDeadline == Tests.at(280))
        #expect(state.tick(at: Tests.at(280)) == [.pointer(.press(.left, DisplayPoint(x: 300, y: 300)))])
        _ = state.pointer(.worker, Pointer(kind: .down, button: 0, location: at, window: 1), at: Tests.at(300))
        #expect(state.macOrder([12, 11], at: Tests.at(301)) == [.pointer(.press(.left, DisplayPoint(x: 300, y: 300)))])
    }

    // MARK: - Keys

    @Test func keysReachTheForegroundsWindow() {
        var (state, _) = Tests.on([Tests.window(1, z: 0)])
        #expect(
            state.key(
                .worker, .keyDown(.a, isRepeat: false, characters: "a"), serial: 7, window: 1, macModifiers: [],
                at: Tests.at(20)) == [.keySteps(.worker, serial: 7, menus: false), .personUsed, .keys([.down(.a)])])
        #expect(
            state.key(.worker, .keyUp(.a), serial: 8, window: 1, macModifiers: [], at: Tests.at(30)) == [
                .keySteps(.worker, serial: 8, menus: false), .keys([.up(.a)]),
            ])
    }

    // Else they wait for the focus the worker asks; Windows' refusal drops them after a second, with the beep.
    @Test func keysWaitForTheFocus() {
        var (state, _) = Tests.on([Tests.window(1, z: 1), Tests.window(2, z: 0, process: 900)])
        let down = state.key(
            .worker, .keyDown(.a, isRepeat: false, characters: "a"), serial: 1, window: 1, macModifiers: [],
            at: Tests.at(20))
        #expect(down == [.keySteps(.worker, serial: 1, menus: false), .personUsed, .act(1, .focus)])
        #expect(
            state.key(.worker, .keyUp(.a), serial: 2, window: 1, macModifiers: [], at: Tests.at(30)) == [
                .keySteps(.worker, serial: 2, menus: false)
            ])
        #expect(
            state.acted(on: 1, .focus, GuestWindowActResult(done: true, foreground: 1)) == [
                .keys([.down(.a), .up(.a)])
            ])
        _ = state.listed(
            FakeGuestDesktop.list([Tests.window(1, z: 1), Tests.window(2, z: 0, process: 900)], generation: 2),
            at: Tests.at(40))
        _ = state.key(
            .worker, .keyDown(.b, isRepeat: false, characters: "b"), serial: 3, window: 1, macModifiers: [],
            at: Tests.at(50))
        #expect(state.acted(on: 1, .focus, GuestWindowActResult(done: false, foreground: 2)).isEmpty)
        #expect(state.nextDeadline == Tests.at(1_050))
        #expect(state.tick(at: Tests.at(1_050)) == [.beep(.worker)])
    }

    // The guest has one keyboard: a key held through one host's window goes up once another host's window is key.
    @Test func keysGoUpWhenTheKeyWindowMovesToAnotherHost() {
        var (state, _) = Tests.on([Tests.window(1, z: 1), Tests.window(2, z: 0, app: "Paint")])
        _ = state.launchersChanged(["Paint"], at: Tests.at(10))
        _ = state.sessionConnected(app: "Paint", at: Tests.at(10))
        let paint = AppsOnlyState.Host.launcher(app: "Paint")
        _ = state.hostReported(paint, [AppWindowReport(id: 2, windowNumber: 12, isKey: true)], at: Tests.at(20))
        _ = state.key(
            paint, .keyDown(.a, isRepeat: false, characters: "a"), serial: 1, window: 2, macModifiers: [],
            at: Tests.at(30))
        let moved = state.hostReported(
            .worker, [AppWindowReport(id: 1, windowNumber: 11, isKey: true)], at: Tests.at(40))
        #expect(moved.contains(.keys([.up(.a)])))
        let again = state.hostReported(paint, [AppWindowReport(id: 2, windowNumber: 12)], at: Tests.at(50))
        #expect(!again.contains { if case .keys = $0 { true } else { false } }, "once")
    }

    // Another Mac app became active: no app window is key, and what the guest holds goes up.
    @Test func keysGoUpWhenNoAppWindowIsKey() {
        var (state, _) = Tests.on([Tests.window(1, z: 0)])
        _ = state.hostReported(.worker, [AppWindowReport(id: 1, windowNumber: 11, isKey: true)], at: Tests.at(20))
        _ = state.key(
            .worker, .keyDown(.a, isRepeat: false, characters: "a"), serial: 1, window: 1, macModifiers: [],
            at: Tests.at(30))
        let resigned = state.hostReported(.worker, [AppWindowReport(id: 1, windowNumber: 11)], at: Tests.at(40))
        #expect(resigned.contains(.keys([.up(.a)])))
        _ = state.key(
            .worker, .keyDown(.b, isRepeat: false, characters: "b"), serial: 2, window: 1, macModifiers: [],
            at: Tests.at(50))
        #expect(state.hostActive(.worker, false) == [.keys([.up(.b)])], "as the machine window's capture on resign")
    }

    // The host's own menus took ⌘Q, so Command's release taps no Windows key; ⌃⌘A reaches the worker's menus.
    @Test func theMenusKeysStayOnTheMac() {
        var (state, _) = Tests.on([Tests.window(1, z: 0)], style: .pc)
        _ = state.key(
            .worker, .modifier(.command, isDown: true), serial: 1, window: 1, macModifiers: [.command], at: Tests.at(20)
        )
        #expect(
            state.key(.worker, .menusTook(.q), serial: 2, window: 1, macModifiers: [.command], at: Tests.at(30)).isEmpty
        )
        #expect(
            state.key(
                .worker, .modifier(.command, isDown: false), serial: 3, window: 1, macModifiers: [], at: Tests.at(40))
                == [.keySteps(.worker, serial: 3, menus: false)])
        var mac = Tests.on([Tests.window(1, z: 0)], style: .mac).state
        _ = mac.key(
            .worker, .modifier(.control, isDown: true), serial: 1, window: 1, macModifiers: [.control], at: Tests.at(20)
        )
        _ = mac.key(
            .worker, .modifier(.command, isDown: true), serial: 2, window: 1, macModifiers: [.control, .command],
            at: Tests.at(30))
        #expect(
            mac.key(
                .worker, .keyDown(.a, isRepeat: false, characters: "a"), serial: 3, window: 1,
                macModifiers: [.control, .command], at: Tests.at(40)) == [.keySteps(.worker, serial: 3, menus: true)])
    }

    // MARK: - Order and focus (ADR-0249 point 9)

    // A window made key on the Mac reads the order, and asks the guest's foreground when keys would not reach it.
    @Test func aKeyWindowAsksTheOrderAndTheFocus() {
        var (state, _) = Tests.on([Tests.window(1, z: 1), Tests.window(2, z: 0, process: 900)])
        let key = state.hostReported(
            .worker,
            [
                AppWindowReport(id: 1, windowNumber: 11, isKey: true, isMain: true),
                AppWindowReport(id: 2, windowNumber: 12),
            ],
            at: Tests.at(20))
        #expect(key == [.readMacOrder, .act(1, .focus)])
        #expect(state.macOrder([11, 12], at: Tests.at(21)) == [.arrange([1, 2])])
        #expect(state.hostActive(.worker, true) == [.readMacOrder])
        #expect(state.hostActive(.worker, false).isEmpty)
    }

    // Windows lets the helper focus an elevated window, which it cannot order.
    @Test func anElevatedKeyWindowAsksTheFocus() {
        var (state, _) = Tests.on([
            Tests.window(1, z: 0), FakeGuestDesktop.window(2, z: 1, process: 900, elevated: true),
        ])
        let key = state.hostReported(
            .worker,
            [AppWindowReport(id: 1, windowNumber: 11), AppWindowReport(id: 2, windowNumber: 12, isKey: true)],
            at: Tests.at(20))
        #expect(key == [.readMacOrder, .act(2, .focus)])
    }

    // MARK: - What the Mac does to a window (ADR-0249 point 10)

    @Test func theMacsMinimiseRestoreAndMoveGoToTheGuest() {
        var (state, _) = Tests.on([Tests.window(1, z: 0)])
        _ = state.hostReported(.worker, [AppWindowReport(id: 1, windowNumber: 11)], at: Tests.at(20))
        #expect(
            state.hostReported(
                .worker, [AppWindowReport(id: 1, windowNumber: 11, isMiniaturized: true)], at: Tests.at(30))
                == [.act(1, .minimize), .frames(false)])
        let hidden = Frame(left: -32000, top: -32000, right: -31840, bottom: -31972)
        _ = state.listed(
            FakeGuestDesktop.list([Tests.window(1, z: 0, frame: hidden, state: .minimized)], generation: 2),
            at: Tests.at(40))
        #expect(
            state.hostReported(.worker, [AppWindowReport(id: 1, windowNumber: 11)], at: Tests.at(50)) == [
                .act(1, .restore), .act(1, .focus), .frames(true),
            ])
        _ = state.listed(FakeGuestDesktop.list([Tests.window(1, z: 0)], generation: 3), at: Tests.at(60))
        let moved = MacRect(x: 100, y: 458.5, width: 607, height: 403.5)
        #expect(
            state.hostReported(.worker, [AppWindowReport(id: 1, windowNumber: 11, frame: moved)], at: Tests.at(70)) == [
                .act(1, .place(Frame(left: 200, top: 100, right: 1414, bottom: 907)))
            ])
    }

    @Test func aHostsActionsAskTheGuest() {
        var (state, _) = Tests.on([Tests.window(1, z: 0)])
        #expect(state.windowAction(.worker, window: 1, .minimize) == [.act(1, .minimize)])
        #expect(state.windowAction(.worker, window: 1, .restore) == [.act(1, .restore), .act(1, .focus)])
        #expect(state.windowAction(.worker, window: 1, .close) == [.act(1, .close)])
        #expect(state.windowAction(.worker, window: 1, .focus) == [.act(1, .focus)])
        #expect(state.windowAction(.worker, window: 5, .close).isEmpty, "not a window of the host")
    }
}
