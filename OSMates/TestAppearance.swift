#if DEBUG
    import AppKit

    // A running app's windows in Dark while the Mac stays as it is, which `-AppleInterfaceStyle Dark` no longer gives on
    // macOS 27, for the window checks the screenshot harness can't make (ADR-0218).
    enum TestAppearance {
        static let key = "TestAppearance"

        @MainActor
        static func apply() {
            if UserDefaults.standard.string(forKey: key) == "dark" {
                NSApp.appearance = NSAppearance(named: .darkAqua)
            }
        }
    }
#endif
