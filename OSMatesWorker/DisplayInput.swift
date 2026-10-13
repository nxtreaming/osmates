import AppKit
import OSMatesDomain
import OSMatesPresentation
import OSMatesVirtualization

// The display view's end of the window's keyboard capture (ADR-0048), which the composition root picks for the engine.
@MainActor
protocol DisplayInput: AnyObject {
    // The router's steps in order, then the pointer event; returns that event when AppKit dispatches it now.
    func deliver(_ steps: [KeyRouter<NSEvent>.Step], pointer: NSEvent?) -> NSEvent?
    // A pointer event the router does not see, such as a drag or a button's release; nil while input waits before it.
    func passes(_ event: NSEvent) -> NSEvent?
    // A pointer event the view's input posted again, which AppKit now dispatches.
    func isRedelivered(_ event: NSEvent) -> Bool
    // What the guest holds goes up there, as when capture ends.
    func release(_ codes: [UInt16])
}

extension PersonInput: DisplayInput {
    func deliver(_ steps: [KeyRouter<NSEvent>.Step], pointer: NSEvent?) -> NSEvent? {
        let steps = steps.compactMap { step -> PersonInput.Step? in
            switch step {
            case .guest(let event): .key(event)
            case .lift(let code): .release([code])
            case .menus(let event): .perform { _ = NSApp.mainMenu?.performKeyEquivalent(with: event) }
            case .pointer: nil
            }
        }
        return deliver(steps, then: pointer)
    }

    func release(_ codes: [UInt16]) {
        _ = deliver([.release(codes)], then: nil)
    }
}

// The engine's view takes the person's keys at once: the window's input turns keep them in order with the pointer
// (ADR-0043).
final class EngineDisplayInput: DisplayInput {
    private let view: NSView

    init(view: NSView) {
        self.view = view
    }

    func deliver(_ steps: [KeyRouter<NSEvent>.Step], pointer: NSEvent?) -> NSEvent? {
        for step in steps {
            switch step {
            case .guest(let event):
                switch event.type {
                case .keyDown: view.keyDown(with: event)
                case .keyUp: view.keyUp(with: event)
                default: view.flagsChanged(with: event)
                }
            case .lift(let code): release([code])
            case .menus(let event): _ = NSApp.mainMenu?.performKeyEquivalent(with: event)
            case .pointer: break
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

    // The view lets a modifier go when its flag is gone.
    func release(_ codes: [UInt16]) {
        for code in codes {
            let isModifier = MacKeyCodes.key(for: code)?.modifier != nil
            guard
                let event = NSEvent.keyEvent(
                    with: isModifier ? .flagsChanged : .keyUp, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window?.windowNumber ?? 0,
                    context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)
            else { continue }
            if isModifier {
                view.flagsChanged(with: event)
            } else {
                view.keyUp(with: event)
            }
        }
    }
}
