import AppKit
import OSMatesDomain
import OSMatesHypervisor
import OSMatesPlatform
import OSMatesPresentation
import OSMatesVirtualization
import Virtualization
import os

// The display view's end of the window's keyboard capture (ADR-0048), which the composition root picks for the engine.
@MainActor
protocol DisplayInput: AnyObject {
    // The view that holds the window's focus while the display has the keyboard.
    var focusView: NSView { get }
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
    // Capture Pointer (ADR-0113): false when the view cannot hold the pointer, as Virtualization.framework's.
    func holdPointer(_ holds: Bool) -> Bool
    func recentrePointer()
}

extension PersonInput: DisplayInput {
    var focusView: NSView { view }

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

    func holdPointer(_ holds: Bool) -> Bool {
        false
    }

    func recentrePointer() {}

    private static var toldTouchTypes = false
}

// The engine's view, and an accelerated Linux display's on Virtualization.framework, take the person's keys from the
// router only, and the pointer themselves: both go to the machine as the window's input in the window's input turns,
// which keep them in order (ADR-0043, ADR-0175).
final class RoutedDisplayInput: DisplayInput {
    private let view: NSView
    private let keys: @Sendable (KeyTransition) -> Void
    private let showsMacPointer: @MainActor (Bool) -> Void
    private let hold: @MainActor (Bool) -> Bool
    private let recentre: @MainActor () -> Void

    init(view: any HypervisorDisplayView, keys: @escaping @Sendable (KeyTransition) -> Void) {
        self.view = view
        self.keys = keys
        showsMacPointer = { view.showsMacPointer = $0 }
        hold = { view.holdPointer($0) }
        recentre = { view.recentrePointer() }
    }

    // A display after the first: the machine's keys, and its own pointer, which Capture Pointer does not hold
    // (ADR-0226).
    init(
        displayView view: NSView, keys: @escaping @Sendable (KeyTransition) -> Void,
        showsMacPointer: @escaping @MainActor (Bool) -> Void
    ) {
        self.view = view
        self.keys = keys
        self.showsMacPointer = showsMacPointer
        hold = { _ in false }
        recentre = {}
    }

    // Capture Pointer has no relative mouse to go to there.
    init(view: AcceleratedInputView, keys: @escaping @Sendable (KeyTransition) -> Void) {
        self.view = view
        self.keys = keys
        showsMacPointer = { view.showsMacPointer = $0 }
        hold = { _ in false }
        recentre = {}
    }

    var focusView: NSView { view }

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
        showsMacPointer(isWatching)
    }

    func holdPointer(_ holds: Bool) -> Bool {
        hold(holds)
    }

    func recentrePointer() {
        recentre()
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
            let event = MacButtonEvent.make(
                type, button: button, location: window.mouseLocationOutsideOfEventStream, window: window)
        else { return }
        switch type {
        case .leftMouseUp: view.mouseUp(with: event)
        case .rightMouseUp: view.rightMouseUp(with: event)
        default: view.otherMouseUp(with: event)
        }
    }
}
