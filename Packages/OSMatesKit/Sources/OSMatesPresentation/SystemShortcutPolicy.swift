import Foundation
import OSMatesDomain

// What a machine's window does with the Mac's system shortcuts, such as ⌘Tab, ⌘Space and Mission Control, while it
// holds the keyboard (ADR-0054). A macOS guest on Virtualization.framework takes them through its view, as they are.
// Every other window keeps every key on the router's path: captured full screen turns the app switcher off, which
// needs no permission, and the Mac's other system shortcuts go off only while the worker is trusted for Accessibility.
public struct SystemShortcutPolicy: Hashable, Sendable {
    public enum StaysWithMac: Hashable, Sendable {
        case nothing
        case systemShortcuts
        // Captured full screen takes ⌘Tab.
        case allButCommandTab
    }

    public var engine: VirtualMachineEngineKind
    public var system: GuestOperatingSystem?
    public var isTrusted: Bool
    public var isCaptured: Bool
    public var isFullScreen: Bool

    public init(
        engine: VirtualMachineEngineKind, system: GuestOperatingSystem?, isTrusted: Bool, isCaptured: Bool,
        isFullScreen: Bool
    ) {
        self.engine = engine
        self.system = system
        self.isTrusted = isTrusted
        self.isCaptured = isCaptured
        self.isFullScreen = isFullScreen
    }

    // The framework's own way, which may hand keys to the guest past the window's router: right for keys that go as
    // they are, wrong for keyboard shortcuts the router turns into the guest's.
    public var viewCapturesSystemKeys: Bool {
        engine == .virtualization && system == .macOS
    }

    public var capturesSystemKeys: Bool {
        viewCapturesSystemKeys && isCaptured
    }

    // Carbon's PushSymbolicHotKeyMode, which changes nothing unless the worker is trusted for Accessibility.
    public var pushesHotKeyMode: Bool {
        !viewCapturesSystemKeys && isCaptured && isTrusted
    }

    // Machine > Keyboard Shortcuts > Allow System Shortcuts…
    public var offersAllow: Bool {
        !viewCapturesSystemKeys && !isTrusted
    }

    // What the capture notice names on its second line.
    public var staysWithMac: StaysWithMac {
        guard offersAllow else { return .nothing }
        return isFullScreen ? .allButCommandTab : .systemShortcuts
    }

    public var systemShortcutsGoToGuest: Bool {
        !offersAllow
    }

    public enum AllowStep: Hashable, Sendable {
        // An alert that says what the trust gives, then the system's prompt.
        case explain
        // macOS prompts once: the person turns the worker on in System Settings.
        case openSettings
    }

    public static func allowStep(hasAsked: Bool) -> AllowStep {
        hasAsked ? .openSettings : .explain
    }
}
