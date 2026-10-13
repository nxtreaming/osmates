import AppKit

// The machine's window, which tells whether its display has the focus, for capturing the keyboard (ADR-0048).
final class MachineWindow: NSWindow {
    var firstResponderChanged: ((NSResponder?) -> Void)?

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let made = super.makeFirstResponder(responder)
        firstResponderChanged?(firstResponder)
        return made
    }
}
