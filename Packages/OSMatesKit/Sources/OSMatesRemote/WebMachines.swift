import Foundation
import OSMatesDomain

// A machine as the page lists it, with the keys its engine's keyboard takes (ADR-0048, ADR-0174).
struct WebMachine: Encodable {
    struct Keys: Encodable {
        struct Entry: Encodable {
            var title: String
            var help: String?
            // The modifiers in order, then the key: the page presses them so and lets go the other way.
            var keys: [String]

            init(_ keys: SendKeys, system: GuestOperatingSystem?) {
                title = WebSendKeys.title(keys)
                help = WebSendKeys.help(keys, system: system)
                let keystroke = keys.keystroke
                self.keys = (KeyModifier.allCases.filter(keystroke.modifiers.contains).map(\.key) + [keystroke.key])
                    .map(\.rawValue)
            }
        }

        var groups: [[Entry]]
        var lacking: [Entry]
        // Keys the machine's keyboard doesn't take, which the page doesn't send.
        var missing: [String]

        init(_ machine: RemoteMachine) {
            let keyboard = SendKeys.Keyboard(machine)
            let system = machine.system
            groups = SendKeys.groups(for: system, keyboard: keyboard).map { $0.map { Entry($0, system: system) } }
            lacking = SendKeys.lacking(for: system, keyboard: keyboard).map { Entry($0, system: system) }
            missing = Key.allCases.filter { !keyboard.takes($0, system: system) }.map(\.rawValue)
        }
    }

    var id: String
    var name: String
    var state: String
    var system: String?
    var driver: String?
    var paused: Bool
    var keys: Keys

    init(_ machine: RemoteMachine) {
        id = machine.id.description
        name = GuestText.printable(machine.name)
        state = machine.state.rawValue
        system = machine.system?.rawValue
        driver = machine.control.map { GuestText.printable($0.name) }
        paused = machine.control?.isPaused ?? false
        keys = Keys(machine)
    }
}

// Send Keys in the words of the app's menus, which the page shows as they are.
enum WebSendKeys {
    static func title(_ keys: SendKeys) -> String {
        switch keys {
        case .controlAltDelete: "Ctrl+Alt+Delete"
        case .taskManager: "Ctrl+Shift+Esc (Task Manager)"
        case .windowsKey: "Windows Key"
        case .windowsV: "Windows+V (Clipboard History)"
        case .windowsL: "Windows+L (Lock)"
        case .windowsR: "Windows+R (Run)"
        case .windowsE: "Windows+E (File Explorer)"
        case .windowsD: "Windows+D (Desktop)"
        case .windowsShiftS: "Windows+Shift+S (Screenshot)"
        case .altTab: "Alt+Tab"
        case .windowsTab: "Windows+Tab (Task View)"
        case .printScreen: "Print Screen"
        case .altPrintScreen: "Alt+Print Screen"
        case .insert: "Insert"
        case .pause: "Pause"
        case .break: "Break (Ctrl+Pause)"
        case .scrollLock: "Scroll Lock"
        case .numLock: "Num Lock"
        case .menu: "Menu"
        case .commandTab: "Command-Tab (App Switcher)"
        case .spotlight: "Command-Space (Spotlight)"
        case .missionControl: "Mission Control"
        case .forceQuit: "Force Quit Applications"
        case .screenshot: "Screenshot"
        case .lockScreen: "Lock Screen"
        case .console(let number): "Ctrl+Alt+F\(number) (Console \(number))"
        }
    }

    static func help(_ keys: SendKeys, system: GuestOperatingSystem?) -> String? {
        switch (keys, system) {
        case (.controlAltDelete, .linux), (.controlAltDelete, nil):
            "The guest decides what this does; a Linux console usually restarts."
        case (.windowsKey, .linux), (.windowsKey, nil): "The Super key, alone."
        default: nil
        }
    }
}
