import Foundation
import OSMatesDomain

// View > Enter Full Screen on All Displays (ADR-0226): a display for each of the Mac's screens in `ScreenOrder`, each
// window placed on its screen and taken to full screen, one transition at a time, as AppKit runs one. A window the
// person closed opens again for its screen, and one already in full screen on another screen leaves it and enters on
// its own. Once a window is in full screen the Mac's arrangement goes to the guest. While it lasts, a screen plugged in
// connects the lowest free port and a screen unplugged takes its display's window out of full screen and disconnects
// the port; the menu bar moving to another screen takes every window out and back in, in the new order. A window that
// leaves full screen by itself leaves alone; the last one out, or the command, ends it, and the ports go back to the
// machine's count.
public struct AllDisplaysFullScreen: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case off
        case entering
        case on
        case leaving
    }

    // Why the command is dimmed.
    public enum Unavailable: Equatable, Sendable {
        case oneDisplay(OneDisplayReason)
        case oneScreen
    }

    public enum Action: Equatable, Sendable {
        // "Displays have separate Spaces" is off: the person reads how to turn it on.
        case explainSeparateSpaces
        // The ports with monitors while it lasts, port 0 among them.
        case connect(Set<Int>)
        // The windows of these displays that the person closed open again, as every screen shows its display.
        case reopenWindows(Set<Int>)
        // The ports go back to the machine's count, and the guest arranges its displays again.
        case restoreConnections
        // The display's window goes inside the screen's visible frame, then into full screen.
        case enterFullScreen(display: Int, screen: MacScreen)
        case exitFullScreen(display: Int)
        // Once the displays that entered took their sizes there, the guest takes the Mac's arrangement.
        case arrange(MacArrangement)
        // The windows leave full screen and take sizes of their own, which the Mac's arrangement no longer holds.
        case stopArranging
    }

    enum Window: Equatable, Sendable {
        // Its port is connected, and the guest has yet to set the display up.
        case waiting
        // Its window shows and waits its turn.
        case queued
        case entering
        case fullScreen
        case leaveQueued
        case leaving
        // It left full screen by itself, or could not enter it.
        case windowed
    }

    public private(set) var phase = Phase.off
    // Each display's screen while it lasts.
    public private(set) var assignment: [Int: MacScreen] = [:]
    private(set) var windows: [Int: Window] = [:]
    // The displays whose windows show; the machine's window, display 0, always does.
    private var shown: Set<Int> = [0]
    // Displays whose screens went, which disconnect once their windows are out of full screen.
    private var removing: Set<Int> = []
    // The window AppKit takes in or out of full screen now.
    private var moving: Int?
    private var screens: [MacScreen] = []
    // The menu bar moved to another screen: once every window is out, they all enter again.
    private var reenters = false
    // Windows in full screen on another screen than their own, which enter again once they are out.
    private var relocating: Set<Int> = []

    public init() {}

    public var isOn: Bool {
        phase != .off
    }

    public static func unavailable(oneDisplay reason: OneDisplayReason?, screens: Int) -> Unavailable? {
        if let reason { return .oneDisplay(reason) }
        return screens < 2 ? .oneScreen : nil
    }

    // The menu's command: Enter while off, Exit while on.
    public mutating func choose(screens: [MacScreen], separateSpaces: Bool, oneDisplay reason: OneDisplayReason?)
        -> [Action]
    {
        switch phase {
        case .off:
            guard Self.unavailable(oneDisplay: reason, screens: screens.count) == nil else { return [] }
            guard separateSpaces else { return [.explainSeparateSpaces] }
            return enter(screens)
        case .entering, .on:
            reenters = false
            return leave()
        case .leaving:
            return []
        }
    }

    // The guest set a display up after its port connected, and its window shows.
    public mutating func windowShown(_ display: Int) -> [Action] {
        shown.insert(display)
        guard phase == .entering || phase == .on, windows[display] == .waiting else { return [] }
        windows[display] = .queued
        phase = .entering
        return next()
    }

    // The port lost its monitor, or the person closed the window.
    public mutating func windowHidden(_ display: Int) -> [Action] {
        guard display != 0 else { return [] }
        shown.remove(display)
        switch windows[display] {
        case .queued?:
            windows[display] = .waiting
            return []
        case .fullScreen?, .leaveQueued?:
            windows[display] = .windowed
            return endIfDone()
        default:
            return []
        }
    }

    public mutating func windowEntered(_ display: Int) -> [Action] {
        if moving == display { moving = nil }
        guard phase != .off, windows[display] != nil else { return [] }
        windows[display] = phase == .leaving || removing.contains(display) ? .leaveQueued : .fullScreen
        if phase == .entering, !windows.values.contains(where: { $0 == .queued || $0 == .entering }) {
            phase = .on
        }
        return next() + (phase == .leaving ? [] : [.arrange(arrangement)])
    }

    public mutating func windowFailedToEnter(_ display: Int) -> [Action] {
        if moving == display { moving = nil }
        relocating.remove(display)
        guard phase != .off, windows[display] != nil else { return [] }
        windows[display] = .windowed
        return disconnectIfRemoved(display) + next() + endIfDone()
    }

    // The window to take to full screen was in full screen already, on another screen than its own: it leaves first.
    public mutating func windowOnAnotherScreen(_ display: Int) -> [Action] {
        guard phase == .entering || phase == .on, moving == display, windows[display] == .entering else { return [] }
        relocating.insert(display)
        windows[display] = .leaving
        return [.exitFullScreen(display: display)]
    }

    // Out of full screen: the mode's exit, a screen that went, the person's own, or a window on its way to its screen.
    public mutating func windowExited(_ display: Int) -> [Action] {
        if moving == display { moving = nil }
        let relocates = relocating.remove(display) != nil
        guard phase != .off, windows[display] != nil else { return [] }
        if relocates, phase != .leaving, !removing.contains(display), assignment[display] != nil {
            windows[display] = shown.contains(display) ? .queued : .waiting
            phase = .entering
            return next()
        }
        windows[display] = .windowed
        return disconnectIfRemoved(display) + next() + endIfDone()
    }

    // A settled change of the Mac's screens.
    public mutating func screensChanged(to screens: [MacScreen]) -> [Action] {
        self.screens = screens
        guard phase == .entering || phase == .on else { return [] }
        if let first = screens.first, assignment[0]?.id != first.id {
            reenters = true
            return leave()
        }
        let ids = Set(screens.map(\.id))
        let before = Set(assignment.keys)
        var ports = before
        for (display, screen) in assignment where !ids.contains(screen.id) {
            switch windows[display] {
            case .fullScreen?:
                windows[display] = .leaveQueued
                removing.insert(display)
            case .entering?, .leaving?, .leaveQueued?:
                removing.insert(display)
            default:
                assignment[display] = nil
                windows[display] = nil
                ports.remove(display)
            }
        }
        for (display, screen) in assignment {
            if let now = screens.first(where: { $0.id == screen.id }) {
                assignment[display] = now
            }
        }
        let assigned = Set(assignment.values.map(\.id))
        var added: Set<Int> = []
        for screen in ScreenOrder.sorted(screens) where !assigned.contains(screen.id) {
            guard let port = DisplaySpec.indices.first(where: { assignment[$0] == nil }) else { break }
            assignment[port] = screen
            windows[port] = shown.contains(port) ? .queued : .waiting
            ports.insert(port)
            added.insert(port)
            phase = .entering
        }
        let connect: [Action] = ports == before ? [] : [.connect(ports)]
        return connect + reopen(added) + next() + [.arrange(arrangement)]
    }

    // The machine stopped, and its windows went with it.
    public mutating func machineStopped() {
        self = AllDisplaysFullScreen()
    }

    private func reopen(_ displays: Set<Int>) -> [Action] {
        let hidden = displays.subtracting(shown)
        return hidden.isEmpty ? [] : [.reopenWindows(hidden)]
    }

    // The screens of the displays the mode keeps.
    public var arrangement: MacArrangement {
        MacArrangement(screens: assignment.filter { !removing.contains($0.key) })
    }

    private mutating func enter(_ screens: [MacScreen]) -> [Action] {
        self.screens = screens
        reenters = false
        removing = []
        relocating = []
        phase = .entering
        assignment = Dictionary(uniqueKeysWithValues: ScreenOrder.order(screens).enumerated().map { ($0, $1) })
        windows = assignment.keys.reduce(into: [:]) { windows, display in
            windows[display] = shown.contains(display) ? .queued : .waiting
        }
        return [.connect(Set(assignment.keys))] + reopen(Set(assignment.keys)) + next()
    }

    private mutating func leave() -> [Action] {
        phase = .leaving
        for (display, window) in windows {
            switch window {
            case .fullScreen: windows[display] = .leaveQueued
            case .queued, .waiting: windows[display] = .windowed
            case .entering, .leaveQueued, .leaving, .windowed: break
            }
        }
        return [.stopArranging] + next() + endIfDone()
    }

    // One transition at a time: windows out first, then in.
    private mutating func next() -> [Action] {
        guard moving == nil else { return [] }
        let displays = windows.keys.sorted()
        if let display = displays.first(where: { windows[$0] == .leaveQueued }) {
            moving = display
            windows[display] = .leaving
            return [.exitFullScreen(display: display)]
        }
        if let display = displays.first(where: { windows[$0] == .queued }), let screen = assignment[display] {
            moving = display
            windows[display] = .entering
            return [.enterFullScreen(display: display, screen: screen)]
        }
        return []
    }

    private mutating func disconnectIfRemoved(_ display: Int) -> [Action] {
        guard removing.remove(display) != nil else { return [] }
        assignment[display] = nil
        windows[display] = nil
        let connect = Action.connect(Set(assignment.keys))
        return phase == .leaving ? [connect] : [connect, .arrange(arrangement)]
    }

    // No window of the mode is in full screen or on its way there.
    private mutating func endIfDone() -> [Action] {
        guard phase != .off, moving == nil,
            !windows.values.contains(where: { [.queued, .entering, .fullScreen, .leaveQueued, .leaving].contains($0) })
        else { return [] }
        if reenters {
            return enter(screens)
        }
        self = AllDisplaysFullScreen(shown: shown, screens: screens)
        return [.restoreConnections]
    }

    private init(shown: Set<Int>, screens: [MacScreen]) {
        self.shown = shown
        self.screens = screens
    }
}
