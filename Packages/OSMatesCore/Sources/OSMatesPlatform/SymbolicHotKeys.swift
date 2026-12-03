// kAXTrustedCheckOptionPrompt is a mutable C global to Swift.
@preconcurrency import ApplicationServices
import Carbon.HIToolbox
import OSMatesApplication

// Carbon's symbolic hot keys, which only an app trusted for Accessibility can turn off (ADR-0054).
@MainActor
public final class SymbolicHotKeys: HostSystemShortcuts {
    private var token: UnsafeMutableRawPointer?

    public init() {}

    public var isTrusted: Bool {
        AXIsProcessTrusted()
    }

    public func askForTrust() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue()
        _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
    }

    // Zooming, inverted colours and contrast keep their shortcuts.
    public func turnOff() {
        guard token == nil else { return }
        token = PushSymbolicHotKeyMode(OptionBits(kHIHotKeyModeAllDisabledExceptUniversalAccess))
    }

    public func turnOn() {
        guard let token else { return }
        PopSymbolicHotKeyMode(token)
        self.token = nil
    }
}
