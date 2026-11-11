import Foundation
import OSMatesDomain

// Send Keys as the machine window and a paired Mac's machine window both offer it (ADR-0048, ADR-0054).
public enum SendKeysWords {
    public static var menu: String { String(localized: "Send Keys", bundle: .module) }
    public static var toolbarLabel: String { String(localized: "Keys", bundle: .module) }
    public static var toolbarHelp: String {
        String(localized: "Send keys the Mac keeps for itself or lacks", bundle: .module)
    }
    public static var lacking: String { String(localized: "Keys a Mac Keyboard Lacks", bundle: .module) }

    public static func title(_ keys: SendKeys) -> String {
        switch keys {
        case .controlAltDelete: String(localized: "Ctrl+Alt+Delete", bundle: .module)
        case .taskManager: String(localized: "Ctrl+Shift+Esc (Task Manager)", bundle: .module)
        case .windowsKey: String(localized: "Windows Key", bundle: .module)
        case .windowsV: String(localized: "Windows+V (Clipboard History)", bundle: .module)
        case .windowsL: String(localized: "Windows+L (Lock)", bundle: .module)
        case .windowsR: String(localized: "Windows+R (Run)", bundle: .module)
        case .windowsE: String(localized: "Windows+E (File Explorer)", bundle: .module)
        case .windowsD: String(localized: "Windows+D (Desktop)", bundle: .module)
        case .windowsShiftS: String(localized: "Windows+Shift+S (Screenshot)", bundle: .module)
        case .altTab: String(localized: "Alt+Tab", bundle: .module)
        case .windowsTab: String(localized: "Windows+Tab (Task View)", bundle: .module)
        case .printScreen: String(localized: "Print Screen", bundle: .module)
        case .altPrintScreen: String(localized: "Alt+Print Screen", bundle: .module)
        case .insert: String(localized: "Insert", bundle: .module)
        case .pause: String(localized: "Pause", bundle: .module)
        case .break: String(localized: "Break (Ctrl+Pause)", bundle: .module)
        case .scrollLock: String(localized: "Scroll Lock", bundle: .module)
        case .numLock: String(localized: "Num Lock", bundle: .module)
        case .menu: String(localized: "Menu", bundle: .module)
        case .commandTab: String(localized: "Command-Tab (App Switcher)", bundle: .module)
        case .spotlight: String(localized: "Command-Space (Spotlight)", bundle: .module)
        case .missionControl: String(localized: "Mission Control", bundle: .module)
        case .forceQuit: String(localized: "Force Quit Applications", bundle: .module)
        case .screenshot: String(localized: "Screenshot", bundle: .module)
        case .lockScreen: String(localized: "Lock Screen", bundle: .module)
        case .console(let number): String(localized: "Ctrl+Alt+F\(number) (Console \(number))", bundle: .module)
        }
    }

    // A Linux guest decides what Ctrl+Alt+Delete does; a console usually restarts.
    public static func help(_ keys: SendKeys, system: GuestOperatingSystem?) -> String? {
        switch (keys, system) {
        case (.controlAltDelete, .linux), (.controlAltDelete, nil):
            String(localized: "The guest decides what this does; a Linux console usually restarts.", bundle: .module)
        case (.windowsKey, .linux), (.windowsKey, nil):
            String(localized: "The Super key, alone.", bundle: .module)
        default: nil
        }
    }
}
