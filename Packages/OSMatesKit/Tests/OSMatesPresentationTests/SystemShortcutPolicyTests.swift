import OSMatesDomain
import OSMatesPresentation
import Testing

// What a machine's window does with the Mac's system shortcuts while it holds the keyboard (ADR-0054).
@Suite struct SystemShortcutPolicyTests {
    static func policy(
        _ engine: VirtualMachineEngineKind = .hypervisor, _ system: GuestOperatingSystem? = .windows,
        trusted: Bool = false, captured: Bool = true, fullScreen: Bool = false
    ) -> SystemShortcutPolicy {
        SystemShortcutPolicy(
            engine: engine, system: system, isTrusted: trusted, isCaptured: captured, isFullScreen: fullScreen)
    }

    @Test func macOSFrameworkWindowsCaptureSystemKeysOnlyWhileCaptured() {
        #expect(Self.policy(.virtualization, .macOS).capturesSystemKeys)
        #expect(!Self.policy(.virtualization, .macOS, captured: false).capturesSystemKeys)
        #expect(!Self.policy(.virtualization, .macOS).offersAllow, "Apple's own way needs no trust of ours")
        #expect(Self.policy(.virtualization, .macOS).systemShortcutsGoToGuest)
    }

    // The framework's way may hand keys to the guest past the router, which makes the keyboard shortcuts.
    @Test func linuxFrameworkWindowsTakeTheEnginesWay() {
        let linux = Self.policy(.virtualization, .linux)
        #expect(!linux.capturesSystemKeys && linux.offersAllow)
        #expect(!linux.viewCapturesSystemKeys)
    }

    @Test func engineWindowsPushTheHotKeyModeOnlyWhenTrusted() {
        #expect(Self.policy(trusted: true).pushesHotKeyMode)
        #expect(!Self.policy().pushesHotKeyMode)
        #expect(!Self.policy(trusted: true, captured: false).pushesHotKeyMode)
        #expect(!Self.policy(.virtualization, .macOS, trusted: true).pushesHotKeyMode)
    }

    @Test func noticeNamesWhatStaysWithTheMac() {
        #expect(Self.policy().staysWithMac == .systemShortcuts)
        #expect(Self.policy(fullScreen: true).staysWithMac == .allButCommandTab)
        #expect(Self.policy(trusted: true).staysWithMac == .nothing)
        #expect(Self.policy(.virtualization, .macOS).staysWithMac == .nothing)
        #expect(!Self.policy().systemShortcutsGoToGuest && Self.policy(trusted: true).systemShortcutsGoToGuest)
    }

    @Test func allowItemShowsOnlyOnUntrustedWindowsOfTheRouter() {
        #expect(Self.policy(captured: false).offersAllow)
        #expect(!Self.policy(trusted: true).offersAllow)
        #expect(!Self.policy(.virtualization, .macOS).offersAllow)
    }

    @Test func secondAllowShowsTheSettingsAlert() {
        #expect(SystemShortcutPolicy.allowStep(hasAsked: false) == .explain)
        #expect(SystemShortcutPolicy.allowStep(hasAsked: true) == .openSettings)
    }
}
