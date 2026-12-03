import AppKit
import OSMatesDomain

// AppKit's mouse button events: which button an event is, the events the window makes for a button, and the right
// button's event for a Control-click in Mac Style (ADR-0113).
public enum MacButtonEvent {
    // NSEvent's numbers: 2 is the middle button, 3 and 4 the side ones.
    public static func button(of event: NSEvent) -> MouseButton? {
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

    public static func number(of button: MouseButton) -> Int {
        switch button {
        case .left: 0
        case .right: 1
        case .middle: 2
        case .back: 3
        case .forward: 4
        }
    }

    @MainActor
    public static func make(_ type: NSEvent.EventType, button: MouseButton, location: NSPoint, window: NSWindow)
        -> NSEvent?
    {
        guard
            let made = NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0),
            let copy = made.cgEvent?.copy()
        else { return nil }
        // NSEvent.mouseEvent leaves the button number at 0, by which views tell the other buttons apart.
        copy.setIntegerValueField(.mouseEventButtonNumber, value: Int64(number(of: button)))
        return NSEvent(cgEvent: copy)
    }

    // The right button's press, drag or release in place of the left's, with its place, click count and time, and its
    // modifiers but Control; nil for other events.
    public static func secondary(of event: NSEvent) -> NSEvent? {
        let type: CGEventType
        switch event.type {
        case .leftMouseDown: type = .rightMouseDown
        case .leftMouseDragged: type = .rightMouseDragged
        case .leftMouseUp: type = .rightMouseUp
        default: return nil
        }
        guard let copy = event.cgEvent?.copy() else { return nil }
        copy.type = type
        copy.setIntegerValueField(.mouseEventButtonNumber, value: Int64(number(of: .right)))
        copy.flags.remove(.maskControl)
        return NSEvent(cgEvent: copy)
    }
}
