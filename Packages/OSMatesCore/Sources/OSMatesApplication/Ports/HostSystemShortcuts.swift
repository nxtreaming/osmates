// The Mac's system shortcuts, such as ⌘Tab, ⌘Space and Mission Control, which an app trusted for Accessibility can
// turn off while it is frontmost; they come back when it deactivates or exits (ADR-0054).
@MainActor
public protocol HostSystemShortcuts: AnyObject {
    var isTrusted: Bool { get }
    // The system shows its prompt once per app; later answers are the person's, in System Settings.
    func askForTrust()
    func turnOff()
    func turnOn()
}
