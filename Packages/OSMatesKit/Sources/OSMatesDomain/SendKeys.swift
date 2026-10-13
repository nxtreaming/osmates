import Foundation

// Keys macOS keeps while the window holds the keyboard, or that the Mac's paste stands in for (ADR-0048).
public enum SendKeys: Hashable, Sendable {
    case controlAltDelete
    // The Windows key, or Super, alone.
    case windowsKey
    // The clipboard history, which ⌘V cannot reach while it is the Mac's paste.
    case windowsV
    case altTab
    case windowsTab
    case printScreen
    case commandTab
    case spotlight
    case missionControl
    case forceQuit
    case screenshot
    case lockScreen
    // Ctrl+Alt+F1 to F6, a Linux virtual console.
    case console(Int)

    public var keystroke: Keystroke {
        switch self {
        case .controlAltDelete: Keystroke(.forwardDelete, modifiers: [.control, .option])
        case .windowsKey: Keystroke(.command)
        case .windowsV: Keystroke(.v, modifiers: [.command])
        case .altTab: Keystroke(.tab, modifiers: [.option])
        case .windowsTab: Keystroke(.tab, modifiers: [.command])
        case .printScreen: Keystroke(.printScreen)
        case .commandTab: Keystroke(.tab, modifiers: [.command])
        case .spotlight: Keystroke(.space, modifiers: [.command])
        case .missionControl: Keystroke(.up, modifiers: [.control])
        case .forceQuit: Keystroke(.escape, modifiers: [.option, .command])
        case .screenshot: Keystroke(.digit5, modifiers: [.shift, .command])
        case .lockScreen: Keystroke(.q, modifiers: [.control, .command])
        case .console(let number):
            Keystroke(Key(rawValue: "f\(min(max(number, 1), 6))") ?? .f1, modifiers: [.control, .option])
        }
    }

    // What a system's guest gets; a Linux machine's console changes on Ctrl+Alt+F1 to F6 and its Ctrl+Alt+Delete is the
    // guest's to answer. Virtualization.framework's keyboards are Apple's, without the keys Apple's keyboards lack.
    public static func list(for system: GuestOperatingSystem?, engine: VirtualMachineEngineKind) -> [SendKeys] {
        let all: [SendKeys] =
            switch system {
            case .windows: [.controlAltDelete, .windowsKey, .windowsV, .altTab, .windowsTab, .printScreen]
            case .macOS: [.commandTab, .spotlight, .missionControl, .forceQuit, .screenshot, .lockScreen]
            case .linux, nil: [.controlAltDelete] + (1...6).map(SendKeys.console) + [.windowsKey, .altTab]
            }
        guard engine == .virtualization else { return all }
        return all.filter { MacKeyCodes.code(of: $0.keystroke.key) != nil }
    }
}
