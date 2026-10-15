import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// When the window turns the Mac's system shortcuts off and back on (ADR-0054).
@MainActor
@Suite struct SystemShortcutsTests {
    enum End: CaseIterable {
        case release
        // A close orders the window out, which resigns key.
        case resignKey
        // A stop ends capture as a pause does.
        case pause

        func apply(to state: inout CaptureState) {
            switch self {
            case .release: _ = state.personReleases()
            case .resignKey: _ = state.keyChanged(windowIsKey: false)
            case .pause: _ = state.machineChanged(takesInput: false)
            }
        }
    }

    static func capture(_ state: inout CaptureState) {
        _ = state.machineChanged(takesInput: true)
        _ = state.keyChanged(windowIsKey: true)
        _ = state.focusChanged(displayHasFocus: true)
    }

    @Test(arguments: End.allCases)
    func popsAtReleaseResignKeyPauseStopAndClose(_ end: End) {
        let host = FakeHostSystemShortcuts(isTrusted: true)
        let shortcuts = SystemShortcuts(host: host, engine: .hypervisor, system: .windows)
        var state = CaptureState()
        Self.capture(&state)
        #expect(shortcuts.windowChanged(isCaptured: state.isCaptured, isFullScreen: false).pushesHotKeyMode)

        end.apply(to: &state)
        let policy = shortcuts.windowChanged(isCaptured: state.isCaptured, isFullScreen: false)

        #expect(!policy.pushesHotKeyMode)
        #expect(host.calls == [.turnOff, .turnOn])
    }

    @Test func pushesOncePerCapture() {
        let host = FakeHostSystemShortcuts(isTrusted: true)
        let shortcuts = SystemShortcuts(host: host, engine: .hypervisor, system: .windows)

        _ = shortcuts.windowChanged(isCaptured: true, isFullScreen: false)
        _ = shortcuts.windowChanged(isCaptured: true, isFullScreen: true)
        _ = shortcuts.windowChanged(isCaptured: true, isFullScreen: false)
        #expect(host.calls == [.turnOff])
        _ = shortcuts.windowChanged(isCaptured: false, isFullScreen: false)
        _ = shortcuts.windowChanged(isCaptured: false, isFullScreen: true)
        _ = shortcuts.windowChanged(isCaptured: true, isFullScreen: true)

        #expect(host.calls == [.turnOff, .turnOn, .turnOff])
    }

    @Test func readsTrustAtEachCaptureStart() {
        let host = FakeHostSystemShortcuts()
        let shortcuts = SystemShortcuts(host: host, engine: .virtualization, system: .linux)
        #expect(shortcuts.windowChanged(isCaptured: true, isFullScreen: false).staysWithMac == .systemShortcuts)

        // Trusted during a capture: the capture keeps what it read, and the Allow item goes at once.
        host.isTrusted = true
        #expect(shortcuts.windowChanged(isCaptured: true, isFullScreen: true).staysWithMac == .allButCommandTab)
        #expect(host.calls.isEmpty)
        #expect(!shortcuts.offersAllow)
        _ = shortcuts.windowChanged(isCaptured: false, isFullScreen: false)
        #expect(shortcuts.windowChanged(isCaptured: true, isFullScreen: false).systemShortcutsGoToGuest)
        #expect(host.calls == [.turnOff])

        // Revoked during a capture: the mode stays until that capture ends, and the next is untrusted.
        host.isTrusted = false
        #expect(shortcuts.windowChanged(isCaptured: true, isFullScreen: false).pushesHotKeyMode)
        #expect(shortcuts.offersAllow)
        _ = shortcuts.windowChanged(isCaptured: false, isFullScreen: false)
        let next = shortcuts.windowChanged(isCaptured: true, isFullScreen: false)

        #expect(next.staysWithMac == .systemShortcuts && !next.pushesHotKeyMode)
        #expect(host.calls == [.turnOff, .turnOn])
    }
}
