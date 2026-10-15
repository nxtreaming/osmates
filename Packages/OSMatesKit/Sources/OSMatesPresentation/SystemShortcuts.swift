import OSMatesApplication
import OSMatesDomain

// The window's end of the Mac's system shortcuts (ADR-0054). The trust is read when a capture starts, so revoking it
// gives the untrusted behaviour at the next one; the hot key mode goes off once per capture and back on when the
// capture ends, whatever ends it: a release, the window resigning key or closing, a pause, a stop.
@MainActor
public final class SystemShortcuts {
    private let host: any HostSystemShortcuts
    private let engine: VirtualMachineEngineKind
    private let system: GuestOperatingSystem?
    private var isTrusted = false
    private var isCaptured = false
    private var isFullScreen = false
    private var areOff = false

    public init(host: any HostSystemShortcuts, engine: VirtualMachineEngineKind, system: GuestOperatingSystem?) {
        self.host = host
        self.engine = engine
        self.system = system
    }

    public var policy: SystemShortcutPolicy {
        SystemShortcutPolicy(
            engine: engine, system: system, isTrusted: isTrusted, isCaptured: isCaptured, isFullScreen: isFullScreen)
    }

    // At each change of the window's capture or full screen.
    public func windowChanged(isCaptured: Bool, isFullScreen: Bool) -> SystemShortcutPolicy {
        if isCaptured, !self.isCaptured {
            isTrusted = host.isTrusted
        }
        self.isCaptured = isCaptured
        self.isFullScreen = isFullScreen
        let policy = policy
        if policy.pushesHotKeyMode != areOff {
            areOff = policy.pushesHotKeyMode
            if areOff {
                host.turnOff()
            } else {
                host.turnOn()
            }
        }
        return policy
    }

    // Machine > Keyboard Shortcuts > Allow System Shortcuts…, which follows the trust as it is now.
    public var offersAllow: Bool {
        var policy = policy
        policy.isTrusted = host.isTrusted
        return policy.offersAllow
    }

    public func askForTrust() {
        host.askForTrust()
    }
}
