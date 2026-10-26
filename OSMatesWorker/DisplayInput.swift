import AppKit
import OSMatesDomain
import OSMatesHypervisor
import OSMatesPresentation
import OSMatesVirtualization
import Virtualization
import os

// The display view's end of the window's keyboard capture (ADR-0048), which the composition root picks for the engine.
@MainActor
protocol DisplayInput: AnyObject {
    // The router's steps in order, then the pointer event; returns that event when AppKit dispatches it now.
    func deliver(_ steps: [KeyRouter<NSEvent>.Step], pointer: NSEvent?) -> NSEvent?
    // A pointer event the router does not see, such as a drag or a button's release; nil while input waits before it.
    func passes(_ event: NSEvent) -> NSEvent?
    // A pointer event the view's input posted again, which AppKit now dispatches.
    func isRedelivered(_ event: NSEvent) -> Bool
    // What the guest holds of the person's goes up there, as when capture ends.
    func release(_ held: HeldInput)
    // The framework's own way to the Mac's system shortcuts (ADR-0054); the engine's view has none.
    func capturesSystemKeys(_ captures: Bool)
    // While an agent drives, the person's pointer reaches nothing of the display and the Mac's arrow shows over it
    // (ADR-0085).
    func watch(_ isWatching: Bool, in container: DisplayContainerView)
}

extension PersonInput: DisplayInput {
    func deliver(_ steps: [KeyRouter<NSEvent>.Step], pointer: NSEvent?) -> NSEvent? {
        let steps = steps.compactMap { step -> PersonInput.Step? in
            switch step {
            case .key(let transition, let event): .key(transition, event)
            case .pass(let event): .event(event)
            case .menus(let event): .perform { _ = NSApp.mainMenu?.performKeyEquivalent(with: event) }
            case .pointer: nil
            }
        }
        return deliver(steps, then: pointer)
    }

    func release(_ held: HeldInput) {
        let view = view
        let keys = held.keys.map { PersonInput.Step.key(.up($0), nil) }
        let buttons = held.buttons.map { button in PersonInput.Step.perform { ButtonRelease.send(button, to: view) } }
        _ = deliver(keys + buttons, then: nil)
    }

    // The framework's view takes what hit testing gives it, touches and gestures included, which the cover takes
    // instead.
    func watch(_ isWatching: Bool, in container: DisplayContainerView) {
        if isWatching, !Self.toldTouchTypes, let view = view as? VZVirtualMachineView {
            Self.toldTouchTypes = true
            Logger(subsystem: "com.osmates.OSMates", category: "agent-pointer").debug(
                "the display view takes touches \(view.allowedTouchTypes.rawValue, privacy: .public)")
        }
        container.cover(isWatching)
    }

    private static var toldTouchTypes = false
}

// The engine's view takes the person's keys from the router only, and its keyboard gets them at once: the window's
// input turns keep them in order with the pointer (ADR-0043).
final class EngineDisplayInput: DisplayInput {
    private let view: any HypervisorDisplayView
    private let keys: @Sendable (KeyTransition) -> Void

    init(view: any HypervisorDisplayView, keys: @escaping @Sendable (KeyTransition) -> Void) {
        self.view = view
        self.keys = keys
    }

    func deliver(_ steps: [KeyRouter<NSEvent>.Step], pointer: NSEvent?) -> NSEvent? {
        for step in steps {
            switch step {
            case .key(let transition, _): keys(transition)
            case .menus(let event): _ = NSApp.mainMenu?.performKeyEquivalent(with: event)
            case .pass, .pointer: break
            }
        }
        return pointer
    }

    func passes(_ event: NSEvent) -> NSEvent? {
        event
    }

    func isRedelivered(_ event: NSEvent) -> Bool {
        false
    }

    func release(_ held: HeldInput) {
        for key in held.keys {
            keys(.up(key))
        }
        for button in held.buttons {
            ButtonRelease.send(button, to: view)
        }
    }

    func capturesSystemKeys(_ captures: Bool) {}

    // The view takes no gestures or touches, and moves reach it by its tracking area, which the window's capture drops.
    func watch(_ isWatching: Bool, in container: DisplayContainerView) {
        view.showsMacPointer = isWatching
    }
}

// A button's release where the pointer is, as AppKit sends one, for a view whose window no longer holds the pointer.
@MainActor
enum ButtonRelease {
    static func send(_ button: MouseButton, to view: NSView) {
        guard let window = view.window else { return }
        let type: NSEvent.EventType =
            switch button {
            case .left: .leftMouseUp
            case .right: .rightMouseUp
            case .middle, .back, .forward: .otherMouseUp
            }
        guard
            let made = NSEvent.mouseEvent(
                with: type, location: window.mouseLocationOutsideOfEventStream, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 0),
            let copy = made.cgEvent?.copy()
        else { return }
        // NSEvent.mouseEvent leaves the button number at 0, by which views tell the other buttons apart.
        copy.setIntegerValueField(.mouseEventButtonNumber, value: Int64(number(of: button)))
        guard let event = NSEvent(cgEvent: copy) else { return }
        switch type {
        case .leftMouseUp: view.mouseUp(with: event)
        case .rightMouseUp: view.rightMouseUp(with: event)
        default: view.otherMouseUp(with: event)
        }
    }

    static func number(of button: MouseButton) -> Int {
        switch button {
        case .left: 0
        case .right: 1
        case .middle: 2
        case .back: 3
        case .forward: 4
        }
    }

    // NSEvent's numbers: 2 is the middle button, 3 and 4 the side ones.
    static func button(of event: NSEvent) -> MouseButton? {
        switch event.type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged: .left
        case .rightMouseDown, .rightMouseUp, .rightMouseDragged: .right
        default:
            switch event.buttonNumber {
            case 2: .middle
            case 3: .back
            case 4: .forward
            default: nil
            }
        }
    }
}
