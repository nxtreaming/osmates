import OSMatesDomain

// The person's time zone, locale and keyboard layouts, read in osmatesd, their LaunchAgent, when a creation begins or
// a Windows file is inspected, and in the app for the creator (ADR-0115, ADR-0125). The worker reads the Mac's copy of
// a macOS guest's layout to type on it.
public protocol HostLocaleSource: Sendable {
    func current() async -> HostLocale
    // Every Apple layout the Mac has installed, enabled or not.
    func installedKeyboardLayouts() async -> [HostKeyboardLayout]
    // What the Mac's copy of an Apple layout gives for a guest's keyboard type, the Mac's own without one; nil when the
    // Mac lacks it.
    func keyMap(of layout: String, keyboardType: Int?) async -> MacKeyMap?
}
