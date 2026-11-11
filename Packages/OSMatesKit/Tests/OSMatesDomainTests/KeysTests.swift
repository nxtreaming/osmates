import Carbon.HIToolbox
import IOKit.hidsystem
import OSMatesDomain
import Testing

// One table of the Mac's key codes for both engines (ADR-0048), checked against HIToolbox's.
@Suite struct MacKeyCodesTests {
    @Test func mapsEveryANSIKeyCode() {
        let letters: [(Key, Int)] = [
            (.a, kVK_ANSI_A), (.b, kVK_ANSI_B), (.c, kVK_ANSI_C), (.d, kVK_ANSI_D), (.e, kVK_ANSI_E), (.f, kVK_ANSI_F),
            (.g, kVK_ANSI_G), (.h, kVK_ANSI_H), (.i, kVK_ANSI_I), (.j, kVK_ANSI_J), (.k, kVK_ANSI_K), (.l, kVK_ANSI_L),
            (.m, kVK_ANSI_M), (.n, kVK_ANSI_N), (.o, kVK_ANSI_O), (.p, kVK_ANSI_P), (.q, kVK_ANSI_Q), (.r, kVK_ANSI_R),
            (.s, kVK_ANSI_S), (.t, kVK_ANSI_T), (.u, kVK_ANSI_U), (.v, kVK_ANSI_V), (.w, kVK_ANSI_W), (.x, kVK_ANSI_X),
            (.y, kVK_ANSI_Y), (.z, kVK_ANSI_Z), (.digit0, kVK_ANSI_0), (.digit1, kVK_ANSI_1), (.digit2, kVK_ANSI_2),
            (.digit3, kVK_ANSI_3), (.digit4, kVK_ANSI_4), (.digit5, kVK_ANSI_5), (.digit6, kVK_ANSI_6),
            (.digit7, kVK_ANSI_7), (.digit8, kVK_ANSI_8), (.digit9, kVK_ANSI_9), (.minus, kVK_ANSI_Minus),
            (.equal, kVK_ANSI_Equal), (.leftBracket, kVK_ANSI_LeftBracket), (.rightBracket, kVK_ANSI_RightBracket),
            (.backslash, kVK_ANSI_Backslash), (.semicolon, kVK_ANSI_Semicolon), (.quote, kVK_ANSI_Quote),
            (.grave, kVK_ANSI_Grave), (.comma, kVK_ANSI_Comma), (.period, kVK_ANSI_Period), (.slash, kVK_ANSI_Slash),
            (.return, kVK_Return), (.tab, kVK_Tab), (.space, kVK_Space), (.delete, kVK_Delete), (.escape, kVK_Escape),
        ]
        for (key, code) in letters {
            #expect(MacKeyCodes.code(of: key) == UInt16(code), "\(key)")
        }
    }

    @Test func mapsModifiersBySide() {
        let modifiers: [(Key, Int)] = [
            (.shift, kVK_Shift), (.rightShift, kVK_RightShift), (.control, kVK_Control),
            (.rightControl, kVK_RightControl), (.option, kVK_Option), (.rightOption, kVK_RightOption),
            (.command, kVK_Command), (.rightCommand, kVK_RightCommand), (.capsLock, kVK_CapsLock),
        ]
        for (key, code) in modifiers {
            #expect(MacKeyCodes.code(of: key) == UInt16(code), "\(key)")
            #expect(MacKeyCodes.key(for: UInt16(code)) == key)
        }
    }

    @Test func mapsFunctionNavigationAndKeypadKeys() {
        let keys: [(Key, Int)] = [
            (.f1, kVK_F1), (.f2, kVK_F2), (.f3, kVK_F3), (.f4, kVK_F4), (.f5, kVK_F5), (.f6, kVK_F6), (.f7, kVK_F7),
            (.f8, kVK_F8), (.f9, kVK_F9), (.f10, kVK_F10), (.f11, kVK_F11), (.f12, kVK_F12), (.f13, kVK_F13),
            (.f14, kVK_F14), (.f15, kVK_F15), (.f16, kVK_F16), (.f17, kVK_F17), (.f18, kVK_F18), (.f19, kVK_F19),
            (.f20, kVK_F20), (.left, kVK_LeftArrow), (.right, kVK_RightArrow), (.up, kVK_UpArrow),
            (.down, kVK_DownArrow), (.home, kVK_Home), (.end, kVK_End), (.pageUp, kVK_PageUp),
            (.pageDown, kVK_PageDown), (.forwardDelete, kVK_ForwardDelete), (.insert, kVK_Help),
            (.numLock, kVK_ANSI_KeypadClear), (.menu, kVK_ContextualMenu), (.keypad0, kVK_ANSI_Keypad0),
            (.keypad9, kVK_ANSI_Keypad9), (.keypadDecimal, kVK_ANSI_KeypadDecimal),
            (.keypadDivide, kVK_ANSI_KeypadDivide), (.keypadMultiply, kVK_ANSI_KeypadMultiply),
            (.keypadMinus, kVK_ANSI_KeypadMinus), (.keypadPlus, kVK_ANSI_KeypadPlus),
            (.keypadEnter, kVK_ANSI_KeypadEnter), (.keypadEqual, kVK_ANSI_KeypadEquals),
        ]
        for (key, code) in keys {
            #expect(MacKeyCodes.code(of: key) == UInt16(code), "\(key)")
        }
    }

    @Test func tellsEachModifierBySideAsIOKitDoes() {
        let flags: [(Key, Int32)] = [
            (.shift, NX_DEVICELSHIFTKEYMASK), (.rightShift, NX_DEVICERSHIFTKEYMASK), (.control, NX_DEVICELCTLKEYMASK),
            (.rightControl, NX_DEVICERCTLKEYMASK), (.option, NX_DEVICELALTKEYMASK),
            (.rightOption, NX_DEVICERALTKEYMASK),
            (.command, NX_DEVICELCMDKEYMASK), (.rightCommand, NX_DEVICERCMDKEYMASK),
        ]
        for (key, flag) in flags {
            #expect(MacKeyCodes.deviceFlag(of: key) == UInt(flag), "\(key)")
        }
        #expect(MacKeyCodes.deviceFlag(of: .capsLock) == nil && MacKeyCodes.deviceFlag(of: .a) == nil)
    }

    @Test func dropsUnknownCodes() {
        #expect(MacKeyCodes.key(for: UInt16(kVK_Function)) == nil)
        #expect(MacKeyCodes.key(for: 0xFF) == nil)
        for key in [Key.printScreen, .scrollLock, .pause, .f21, .f24] {
            #expect(MacKeyCodes.code(of: key) == nil, "Apple's keyboards have no \(key)")
        }
    }

    @Test func everyKeyRoundTrips() {
        for key in Key.allCases {
            guard let code = MacKeyCodes.code(of: key) else { continue }
            #expect(MacKeyCodes.key(for: code) == key)
        }
    }

    // On ANSI keyboards 50 is the key left of 1; 10, which they lack, is the ISO key next to left Shift.
    @Test func ansiPutsGraveAt50AndIntlBackslashAt10() {
        #expect(MacKeyCodes.key(for: UInt16(kVK_ANSI_Grave), kind: .ansi) == .grave)
        #expect(MacKeyCodes.key(for: UInt16(kVK_ISO_Section), kind: .ansi) == .intlBackslash)
        #expect(MacKeyCodes.key(for: UInt16(kVK_ANSI_Grave), kind: .jis) == .grave)
        #expect(MacKeyCodes.key(for: UInt16(kVK_ISO_Section), kind: .jis) == .intlBackslash)
    }

    // German layouts give ^ for 10 and < for 50 on an ISO keyboard: 10 is left of 1, 50 next to left Shift.
    @Test func isoPutsGraveAt10AndIntlBackslashAt50() {
        #expect(MacKeyCodes.key(for: UInt16(kVK_ISO_Section), kind: .iso) == .grave)
        #expect(MacKeyCodes.key(for: UInt16(kVK_ANSI_Grave), kind: .iso) == .intlBackslash)
    }

    @Test(arguments: [MacKeyboardKind.ansi, .iso, .jis])
    func jisMapsYenRoKeypadCommaEisuAndKana(kind: MacKeyboardKind) {
        #expect(MacKeyCodes.key(for: UInt16(kVK_JIS_Yen), kind: kind) == .intlYen)
        #expect(MacKeyCodes.key(for: UInt16(kVK_JIS_Underscore), kind: kind) == .intlRo)
        #expect(MacKeyCodes.key(for: UInt16(kVK_JIS_KeypadComma), kind: kind) == .keypadComma)
        #expect(MacKeyCodes.key(for: UInt16(kVK_JIS_Eisu), kind: kind) == .lang2)
        #expect(MacKeyCodes.key(for: UInt16(kVK_JIS_Kana), kind: kind) == .lang1)
    }

    @Test(arguments: [MacKeyboardKind.iso, .jis])
    func otherCodesAreTheSameOnEveryKind(kind: MacKeyboardKind) {
        for code in UInt16(0)...0x7F where ![UInt16(kVK_ISO_Section), UInt16(kVK_ANSI_Grave)].contains(code) {
            #expect(MacKeyCodes.key(for: code, kind: kind) == MacKeyCodes.key(for: code, kind: .ansi), "\(code)")
        }
    }

    // What InputSynthesizer sends Virtualization.framework, whose keyboard reads the ANSI convention.
    @Test func synthesizedCodesFollowTheANSIConvention() {
        #expect(MacKeyCodes.code(of: .grave) == UInt16(kVK_ANSI_Grave))
        #expect(MacKeyCodes.code(of: .intlBackslash) == UInt16(kVK_ISO_Section))
        #expect(MacKeyCodes.code(of: .intlYen) == UInt16(kVK_JIS_Yen))
        for key in Key.allCases {
            guard let code = MacKeyCodes.code(of: key) else { continue }
            #expect(MacKeyCodes.key(for: code, kind: .ansi) == key)
        }
    }

    @Test func keysWithoutAMacCodeHaveNone() {
        for key in [Key.kanaMode, .convert, .nonConvert, .printScreen, .scrollLock, .pause, .f21, .f22, .f23, .f24] {
            #expect(MacKeyCodes.code(of: key) == nil, "\(key)")
        }
    }
}

// What Send Keys offers each system (ADR-0048, ADR-0054).
@Suite struct SendKeysTests {
    // Every entry the menus show, the Keys a Mac Keyboard Lacks submenu's too.
    static func all(for system: GuestOperatingSystem, keyboard: SendKeys.Keyboard) -> [SendKeys] {
        SendKeys.groups(for: system, keyboard: keyboard).joined() + SendKeys.lacking(for: system, keyboard: keyboard)
    }

    @Test func windowsListsTaskManagerAndTheWindowsShortcuts() {
        let groups = SendKeys.groups(for: .windows, keyboard: .everyKey)
        #expect(
            groups == [
                [.controlAltDelete, .taskManager],
                [
                    .windowsKey, .windowsTab, .windowsV, .windowsL, .windowsR, .windowsE, .windowsD, .windowsShiftS,
                    .altTab,
                ],
            ])
        #expect(SendKeys.controlAltDelete.keystroke == Keystroke(.forwardDelete, modifiers: [.control, .option]))
        #expect(SendKeys.taskManager.keystroke == Keystroke(.escape, modifiers: [.control, .shift]))
        #expect(SendKeys.windowsShiftS.keystroke == Keystroke(.s, modifiers: [.command, .shift]))
        #expect(SendKeys.windowsL.keystroke == Keystroke(.l, modifiers: [.command]))
    }

    // ⌘V is the Mac's paste while the clipboard carries to the guest, so the history needs its own item.
    @Test func windowsListsWindowsVWhileCommandVIsTheMacPaste() {
        #expect(SendKeys.groups(for: .windows, keyboard: .everyKey).joined().contains(.windowsV))
        #expect(SendKeys.windowsV.keystroke == Keystroke(.v, modifiers: [.command]))
        #expect(SendKeys.windowsKey.keystroke == Keystroke(.command))
    }

    @Test(arguments: [GuestOperatingSystem.windows, .linux])
    func engineWindowsListTheKeysAMacKeyboardLacks(system: GuestOperatingSystem) {
        #expect(
            SendKeys.lacking(for: system, keyboard: .everyKey) == [
                .printScreen, .altPrintScreen, .insert, .pause, .break, .scrollLock, .numLock, .menu,
            ])
        #expect(!SendKeys.groups(for: system, keyboard: .everyKey).joined().contains(.printScreen), "in the submenu")
        #expect(SendKeys.break.keystroke == Keystroke(.pause, modifiers: [.control]))
        #expect(SendKeys.altPrintScreen.keystroke == Keystroke(.printScreen, modifiers: [.option]))
    }

    @Test func everyEntryIsAKeystrokeTheEngineCanSend() {
        for system in [GuestOperatingSystem.windows, .linux, .macOS] {
            for keys in Self.all(for: system, keyboard: .everyKey) {
                #expect(Keystroke(keys.keystroke.description) == keys.keystroke, "\(keys)")
            }
        }
    }

    @Test func macOSListsSystemShortcuts() {
        let keys = SendKeys.groups(for: .macOS, keyboard: .framework)
        #expect(keys == [[.commandTab, .spotlight, .missionControl, .forceQuit, .screenshot, .lockScreen]])
        #expect(SendKeys.missionControl.keystroke == Keystroke(.up, modifiers: [.control]))
        #expect(SendKeys.lacking(for: .macOS, keyboard: .framework).isEmpty)
    }

    @Test func linuxListsConsoleSwitchesAndCtrlAltDelete() {
        let keys = SendKeys.groups(for: .linux, keyboard: .framework)
        #expect(keys.first?.first == .controlAltDelete)
        #expect(keys.joined().contains(.console(2)))
        #expect(SendKeys.console(2).keystroke == Keystroke(.f2, modifiers: [.control, .option]))
    }

    // Help, the context menu key and the JIS keys reached no Linux guest through the framework's USB keyboard.
    @Test func frameworkListsDropKeysWithoutAMacCode() {
        #expect(SendKeys.lacking(for: .linux, keyboard: .framework).isEmpty)
        for keys in Self.all(for: .linux, keyboard: .framework) {
            let key = keys.keystroke.key
            #expect(MacKeyCodes.code(of: key) != nil && !MacKeyCodes.droppedByTheFrameworksUSBKeyboard.contains(key))
        }
    }

    // ADR-0175: the guest agent's keyboard has every key, so its entries are the engine's.
    @Test func aLinuxMachineWith3DAccelerationListsTheEnginesKeys() {
        let keyboard = SendKeys.Keyboard(engine: .virtualization, acceleratedGraphics: true)
        #expect(keyboard == .everyKey)
        #expect(SendKeys.Keyboard(engine: .virtualization, acceleratedGraphics: false) == .framework)
        #expect(SendKeys.Keyboard(engine: .hypervisor, acceleratedGraphics: false) == .everyKey)
        #expect(SendKeys.lacking(for: .linux, keyboard: keyboard).contains(.printScreen))
        for keys in Self.all(for: .linux, keyboard: keyboard) {
            #expect(LinuxKeyCodes.code(ofUsage: KeyboardUsage.of(keys.keystroke.key)) != nil, "\(keys)")
            for modifier in keys.keystroke.modifiers {
                #expect(LinuxKeyCodes.code(ofUsage: KeyboardUsage.of(modifier.key)) != nil, "\(keys)")
            }
        }
    }
}

// Mac Style unless chosen otherwise, and none on macOS (ADR-0054).
@Suite struct ShortcutProfileTests {
    @Test func unsetIsMacStyleForWindowsAndLinux() {
        #expect(ShortcutProfile.effective(nil, for: .windows) == .mac)
        #expect(ShortcutProfile.effective(nil, for: .linux) == .mac)
        #expect(ShortcutProfile.effective(nil, for: nil) == .mac)
        #expect(ShortcutProfile.effective(.pc, for: .windows) == .pc)
    }

    @Test func macOSMachinesRefuseAStyle() throws {
        #expect(ShortcutProfile.effective(.pc, for: .macOS) == nil)
        #expect(throws: ShortcutProfileError.notOnMacOS) { try ShortcutProfile.validate(for: .macOS) }
        try ShortcutProfile.validate(for: .windows)
    }
}
