import Foundation
import OSMatesDomain

// What the person's pointer on the machine's window does while an agent drives and while they do (ADR-0085).
public struct SharedControl: Hashable, Sendable {
    // AppKit's phases of a scroll, a magnification or a rotation, and of a scroll's momentum.
    public enum Phase: Hashable, Sendable {
        case none, began, changed, ended
    }

    public enum Event: Hashable, Sendable {
        case move(overDisplay: Bool)
        case press(MouseButton?, overDisplay: Bool, windowIsKey: Bool)
        case drag(MouseButton?)
        case release(MouseButton?)
        // `moves`: a delta that is not zero; `at`: the event's timestamp in seconds.
        case scroll(overDisplay: Bool, phase: Phase, momentum: Phase, moves: Bool, at: TimeInterval)
        // Magnify, rotate, swipe and smart magnify.
        case gesture(overDisplay: Bool, phase: Phase, at: TimeInterval)
        // A trackpad's touches, pressure, quick look and tablet events, which never take the machine or count.
        case other(overDisplay: Bool)
    }

    public enum Outcome: Hashable, Sendable {
        // On to the guest as before; `counts`: the person's use of the display.
        case pass(counts: Bool)
        case drop
        // The press makes the window key and reaches nothing else; it counts as the person's use.
        case activate
        // The input takes the machine from the agent, makes the window key when it was not, and reaches nothing.
        case takeControl(activates: Bool)
    }

    // A phaseless wheel's events are one gesture until this much time passes without one.
    public static let wheelGestureQuiet: TimeInterval = 0.3

    // The events of one gesture: a began phase, or a phaseless event after a quiet, starts the next.
    private struct Gesture: Hashable, Sendable {
        private var lastPhaseless: TimeInterval?
        // The gesture that took the machine, or activated the window, goes nowhere to its end.
        var drops = false
        var counted = false

        mutating func starts(_ phase: Phase, _ momentum: Phase, at time: TimeInterval) -> Bool {
            guard phase == .none, momentum == .none else {
                lastPhaseless = nil
                return phase == .began
            }
            defer { lastPhaseless = time }
            return lastPhaseless.map { time - $0 >= SharedControl.wheelGestureQuiet } ?? true
        }
    }

    public private(set) var isWatching = false
    // Presses that took the machine or made the window key: their drags and release go nowhere.
    private var swallowed: Set<MouseButton?> = []
    // The person's buttons the guest has down, and those of them the start of watching let go.
    private var guestButtons: Set<MouseButton> = []
    private var lifted: Set<MouseButton> = []
    private var scroll = Gesture()
    private var gesture = Gesture()

    public init() {}

    // Returns the person's buttons the guest has down, for the window to let go; their releases then pass as nothing.
    public mutating func watchingBegan() -> Set<MouseButton> {
        isWatching = true
        lifted = guestButtons
        guestButtons = []
        return lifted
    }

    public mutating func watchingEnded() {
        isWatching = false
        lifted = []
    }

    // `redelivered`: an event the person's input posted again after it waited, from before an agent drove.
    public mutating func route(_ event: Event, redelivered: Bool = false) -> Outcome {
        if isWatching, redelivered {
            if case .release(let button) = event, let button, lifted.remove(button) != nil {
                return .pass(counts: false)
            }
            return .drop
        }
        switch event {
        case .move(let overDisplay):
            return isWatching && overDisplay ? .drop : .pass(counts: false)
        case .other(let overDisplay):
            return isWatching && overDisplay ? .drop : .pass(counts: false)
        case .press(let button, let overDisplay, let windowIsKey):
            guard overDisplay else { return .pass(counts: false) }
            guard isWatching else {
                guard windowIsKey else {
                    swallowed.insert(button)
                    return .activate
                }
                if let button {
                    guestButtons.insert(button)
                }
                return .pass(counts: true)
            }
            swallowed.insert(button)
            return .takeControl(activates: !windowIsKey)
        case .drag(let button):
            if swallowed.contains(button) || isWatching { return .drop }
            return .pass(counts: false)
        case .release(let button):
            if swallowed.remove(button) != nil { return .drop }
            if let button {
                guestButtons.remove(button)
                if isWatching { return lifted.remove(button) != nil ? .pass(counts: false) : .drop }
            }
            return isWatching ? .drop : .pass(counts: false)
        case .scroll(let overDisplay, let phase, let momentum, let moves, let time):
            if scroll.starts(phase, momentum, at: time) {
                scroll.drops = false
                scroll.counted = false
            }
            if scroll.drops {
                if momentum == .ended {
                    scroll.drops = false
                }
                return .drop
            }
            return Self.touch(isWatching, overDisplay: overDisplay, moves: moves, ends: momentum == .ended, &scroll)
        case .gesture(let overDisplay, let phase, let time):
            if gesture.starts(phase, .none, at: time) {
                gesture.drops = false
                gesture.counted = false
            }
            if gesture.drops {
                if phase == .ended {
                    gesture.drops = false
                }
                return .drop
            }
            return Self.touch(isWatching, overDisplay: overDisplay, moves: true, ends: phase == .ended, &gesture)
        }
    }

    // Once a gesture: while watching it takes the machine and the rest of it goes nowhere; else it counts.
    private static func touch(
        _ isWatching: Bool, overDisplay: Bool, moves: Bool, ends: Bool, _ gesture: inout Gesture
    ) -> Outcome {
        guard overDisplay else { return .pass(counts: false) }
        guard isWatching else {
            defer { gesture.counted = gesture.counted || moves }
            return .pass(counts: moves && !gesture.counted)
        }
        guard moves else { return .drop }
        gesture.drops = !ends
        return .takeControl(activates: false)
    }
}
