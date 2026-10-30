import AppKit
import OSMatesDomain
import OSMatesPlatform
import Testing

// A Control-click in Mac Style reaches AppKit as the right button's press, drags and release (ADR-0113), and the
// window's own button events carry their button's number.
@MainActor @Suite struct MacButtonEventTests {
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered,
        defer: false)

    func event(_ type: CGEventType, flags: CGEventFlags = [.maskControl, .maskShift], clicks: Int64 = 2) throws
        -> NSEvent
    {
        let made = try #require(
            CGEvent(
                mouseEventSource: nil, mouseType: type, mouseCursorPosition: CGPoint(x: 40, y: 30), mouseButton: .left))
        made.flags = flags
        made.setIntegerValueField(.mouseEventClickState, value: clicks)
        made.timestamp = 1234
        return try #require(NSEvent(cgEvent: made))
    }

    @Test func aLeftPressBecomesARightPress() throws {
        let press = try event(.leftMouseDown)

        let right = try #require(MacButtonEvent.secondary(of: press))

        #expect(right.type == .rightMouseDown && right.buttonNumber == 1)
        #expect(right.locationInWindow == press.locationInWindow && right.clickCount == 2)
        #expect(right.timestamp == press.timestamp && right.windowNumber == press.windowNumber)
        #expect(!right.modifierFlags.contains(.control) && right.modifierFlags.contains(.shift))
        #expect(MacButtonEvent.button(of: right) == .right)
    }

    @Test func dragsAndReleasesFollow() throws {
        #expect(try MacButtonEvent.secondary(of: event(.leftMouseDragged))?.type == .rightMouseDragged)
        #expect(try MacButtonEvent.secondary(of: event(.leftMouseUp))?.type == .rightMouseUp)
    }

    @Test func otherTypesGiveNil() throws {
        #expect(try MacButtonEvent.secondary(of: event(.rightMouseDown)) == nil)
        #expect(try MacButtonEvent.secondary(of: event(.mouseMoved)) == nil)
    }

    // NSEvent.mouseEvent leaves the button number at 0.
    @Test func madeEventsCarryTheButtonNumber() throws {
        let middle = try #require(
            MacButtonEvent.make(.otherMouseUp, button: .middle, location: NSPoint(x: 5, y: 6), window: window))
        #expect(middle.buttonNumber == 2 && MacButtonEvent.button(of: middle) == .middle)
        #expect(middle.windowNumber == window.windowNumber && middle.locationInWindow == NSPoint(x: 5, y: 6))
        for button in MouseButton.allCases {
            #expect(
                MacButtonEvent.number(of: button) == [.left: 0, .right: 1, .middle: 2, .back: 3, .forward: 4][button])
        }
    }
}
