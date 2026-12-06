#if DEBUG
    import AppKit

    // A running app's windows in Dark or Light while the Mac stays as it is, which `-AppleInterfaceStyle` no longer gives
    // on macOS 27, for the window checks the screenshot harness can't make (ADR-0218).
    enum TestAppearance {
        static let key = "TestAppearance"

        @MainActor
        static func apply() {
            switch UserDefaults.standard.string(forKey: key) {
            case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
            case "light": NSApp.appearance = NSAppearance(named: .aqua)
            default: break
            }
        }
    }
#endif
