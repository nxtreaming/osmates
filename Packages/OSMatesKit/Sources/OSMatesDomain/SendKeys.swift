import Foundation

// Keys macOS keeps while the window holds the keyboard, that the Mac's paste stands in for, or that a Mac keyboard
// lacks (ADR-0048, ADR-0054). They go as input actions, so the window's keyboard shortcuts never change them.
public enum SendKeys: Hashable, Sendable {
    case controlAltDelete
    case taskManager
    // The Windows key, or Super, alone.
    case windowsKey
    // The clipboard history, which ⌘V cannot reach while it is the Mac's paste.
    case windowsV
    case windowsL
    case windowsR
    case windowsE
    case windowsD
    case windowsShiftS
    case altTab
    case windowsTab
    case printScreen
    case altPrintScreen
    case insert
    case pause
    case `break`
    case scrollLock
    case numLock
    case menu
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
        case .taskManager: Keystroke(.escape, modifiers: [.control, .shift])
        case .windowsKey: Keystroke(.command)
        case .windowsV: Keystroke(.v, modifiers: [.command])
        case .windowsL: Keystroke(.l, modifiers: [.command])
        case .windowsR: Keystroke(.r, modifiers: [.command])
        case .windowsE: Keystroke(.e, modifiers: [.command])
        case .windowsD: Keystroke(.d, modifiers: [.command])
        case .windowsShiftS: Keystroke(.s, modifiers: [.command, .shift])
        case .altTab: Keystroke(.tab, modifiers: [.option])
        case .windowsTab: Keystroke(.tab, modifiers: [.command])
        case .printScreen: Keystroke(.printScreen)
        case .altPrintScreen: Keystroke(.printScreen, modifiers: [.option])
        case .insert: Keystroke(.insert)
        case .pause: Keystroke(.pause)
        case .break: Keystroke(.pause, modifiers: [.control])
        case .scrollLock: Keystroke(.scrollLock)
        case .numLock: Keystroke(.numLock)
        case .menu: Keystroke(.menu)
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

    // The keyboard a run's keys reach.
    public enum Keyboard: Hashable, Sendable {
        // The engine's USB keyboard, or the guest agent's of a Linux machine with 3D acceleration (ADR-0175).
        case everyKey
        // Virtualization.framework's, which has only what Apple's keyboards have.
        case framework

        public init(engine: VirtualMachineEngineKind, acceleratedGraphics: Bool) {
            self = engine == .hypervisor || acceleratedGraphics ? .everyKey : .framework
        }

        // A spec file's machine names no engine: Windows runs only on ours, the others get keys both engines take.
        public init(_ machine: RemoteMachine) {
            self.init(
                engine: machine.engine ?? (machine.system == .windows ? .hypervisor : .virtualization),
                acceleratedGraphics: machine.acceleratedGraphics == true)
        }

        // The framework's has only Apple's keys, and its USB keyboard drops a few of those for other systems.
        public func takes(_ key: Key, system: GuestOperatingSystem?) -> Bool {
            guard self == .framework else { return true }
            guard MacKeyCodes.code(of: key) != nil else { return false }
            return system == .macOS || !MacKeyCodes.droppedByTheFrameworksUSBKeyboard.contains(key)
        }
    }

    // What a system's guest gets, in groups the menus separate; a Linux machine's console changes on Ctrl+Alt+F1 to
    // F6 and its Ctrl+Alt+Delete is the guest's to answer.
    public static func groups(for system: GuestOperatingSystem?, keyboard: Keyboard) -> [[SendKeys]] {
        let groups: [[SendKeys]] =
            switch system {
            case .windows:
                [
                    [.controlAltDelete, .taskManager],
                    [
                        .windowsKey, .windowsTab, .windowsV, .windowsL, .windowsR, .windowsE, .windowsD,
                        .windowsShiftS, .altTab,
                    ],
                ]
            case .macOS: [[.commandTab, .spotlight, .missionControl, .forceQuit, .screenshot, .lockScreen]]
            case .linux, nil: [[.controlAltDelete] + (1...6).map(SendKeys.console), [.windowsKey, .altTab]]
            // vt(4) switches its consoles on Ctrl+Alt+F1 to F6 too, and Ctrl+Alt+Delete reboots.
            case .freeBSD: [[.controlAltDelete] + (1...6).map(SendKeys.console)]
            }
        return groups.map { $0.filter { $0.reaches(system, keyboard) } }.filter { !$0.isEmpty }
    }

    // Keys of a PC keyboard that a Mac's lacks.
    public static func lacking(for system: GuestOperatingSystem?, keyboard: Keyboard) -> [SendKeys] {
        guard system != .macOS, keyboard == .everyKey else { return [] }
        return [.printScreen, .altPrintScreen, .insert, .pause, .break, .scrollLock, .numLock, .menu]
    }

    private func reaches(_ system: GuestOperatingSystem?, _ keyboard: Keyboard) -> Bool {
        keyboard.takes(keystroke.key, system: system)
    }
}
