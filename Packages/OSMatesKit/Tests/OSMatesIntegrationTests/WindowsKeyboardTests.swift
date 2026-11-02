import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// WG-04: keys by their places reach Windows' German and Japanese 106/109 layouts (ADR-0054). A recorder on the desktop,
// a form with a text box and a low-level keyboard hook, tells the characters and what the hook saw of each key.
extension IntegrationTests.Windows {
    static let recorderPath = "C:\\Users\\Public\\osmates-keys.ps1"
    static let recordedText = "C:\\Users\\Public\\osmates-keys.txt"
    static let recordedHook = "C:\\Users\\Public\\osmates-hook.txt"

    // The hook writes its list out every 100 ms, so it returns at once: Windows removes a hook that takes longer than
    // LowLevelHooksTimeout.
    static let keyRecorder = """
        param([string]$Layout, [string]$Text, [string]$Hook)
        Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
        using System;
        using System.Collections.Generic;
        using System.IO;
        using System.Runtime.InteropServices;
        using System.Text;
        using System.Windows.Forms;

        public class KeyRecorder : Form
        {
            delegate IntPtr HookProc(int code, IntPtr wParam, IntPtr lParam);

            [StructLayout(LayoutKind.Sequential)]
            struct KeyboardHook
            {
                public uint VirtualKey, ScanCode, Flags, Time;
                public IntPtr Extra;
            }

            [DllImport("user32.dll")] static extern IntPtr LoadKeyboardLayout(string id, uint flags);
            [DllImport("user32.dll")] static extern IntPtr GetKeyboardLayout(uint thread);
            [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
            [DllImport("user32.dll")] static extern IntPtr SetWindowsHookEx(int id, HookProc proc, IntPtr module, uint thread);
            [DllImport("user32.dll")] static extern IntPtr CallNextHookEx(IntPtr hook, int code, IntPtr wParam, IntPtr lParam);
            [DllImport("kernel32.dll")] static extern IntPtr GetModuleHandle(string name);

            static readonly List<string> keys = new List<string>();
            static HookProc proc;
            static IntPtr hook;

            public KeyRecorder(string layout, string text, string hooked)
            {
                Text = "OSMates keys";
                TopMost = true;
                WindowState = FormWindowState.Maximized;
                var box = new TextBox { Multiline = true, Dock = DockStyle.Fill, Font = new System.Drawing.Font("Consolas", 24) };
                box.TextChanged += (s, e) => File.WriteAllText(text, box.Text, new UTF8Encoding(false));
                Controls.Add(box);
                proc = Record;
                hook = SetWindowsHookEx(13, proc, GetModuleHandle(null), 0);
                var language = Convert.ToInt64(layout, 16) & 0xFFFF;
                string active = null;
                var timer = new Timer { Interval = 100 };
                timer.Tick += (s, e) =>
                {
                    // Since Windows 8 LoadKeyboardLayout does nothing unless this process owns the window with the
                    // keyboard focus.
                    if (GetForegroundWindow() == Handle)
                    {
                        if ((GetKeyboardLayout(0).ToInt64() & 0xFFFF) != language) LoadKeyboardLayout(layout, 1);
                        var now = string.Format("layout {0:X8}", GetKeyboardLayout(0).ToInt64());
                        if (now != active) { active = now; lock (keys) keys.Add(now); }
                    }
                    lock (keys) File.WriteAllLines(hooked, keys.ToArray());
                };
                timer.Start();
            }

            static IntPtr Record(int code, IntPtr wParam, IntPtr lParam)
            {
                if (code >= 0)
                {
                    var key = (KeyboardHook)Marshal.PtrToStructure(lParam, typeof(KeyboardHook));
                    lock (keys) keys.Add(string.Format("{0:X2} {1:X2} {2:X2}", key.VirtualKey, key.ScanCode, key.Flags));
                }
                return CallNextHookEx(hook, code, wParam, lParam);
            }
        }
        '@
        [System.Windows.Forms.Application]::Run((New-Object KeyRecorder -ArgumentList $Layout, $Text, $Hook))
        """

    // What a WH_KEYBOARD_LL hook saw of a key going down or up.
    struct HookedKey: CustomStringConvertible {
        var virtualKey: Int
        var scanCode: Int
        var flags: Int

        var isUp: Bool { flags & 0x80 != 0 }
        // LLKHF_INJECTED: the key came from a program, not a keyboard.
        var isInjected: Bool { flags & 0x10 != 0 }
        var isModifier: Bool { [0x10, 0x11, 0x12, 0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5].contains(virtualKey) }

        var description: String { String(format: "%02X %02X %02X", virtualKey, scanCode, flags) }
    }

    func checksTheKeyboardLayouts(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        // A run that stopped between the restarts left the 106/109 layout on, which the German keys would go through.
        if try hasTheJapaneseHardwareLayout(name, in: environment) {
            try setsTheJapaneseHardwareLayout(false, of: name, in: environment)
            try await restartsAndSignsIn(run)
            run.note("it set the US hardware layout back and restarted Windows first")
        }
        let script = environment.workDirectory.appending(path: "\(name)-keys.ps1")
        try Data(Self.keyRecorder.utf8).write(to: script)
        defer { try? FileManager.default.removeItem(at: script) }
        try environment.run(environment.cli, "vm", "copy", script.path, "\(name):\(Self.recorderPath)")

        // German: Y and Z swap, the key next to left Shift is < and >, AltGr on it |, AltGr+Q @, the key left of 1 a
        // dead ^. AltGr is the right Option key held, which only input actions name apart from the left one.
        try await records(name, layout: "00000407", in: environment)
        try environment.run(environment.cli, "vm", "key", name, "y", "z", "intl-backslash", "shift+intl-backslash")
        let session = try MCPSession(environment: environment, machine: name)
        defer { session.close() }
        _ = try session.call(
            "input_actions",
            [
                "vm": name,
                "actions": [
                    ["action": "key_down", "key": "AltGr"], ["action": "key", "text": "IntlBackslash"],
                    ["action": "key", "text": "q"], ["action": "key_up", "key": "AltGr"],
                ],
            ])
        try environment.run(environment.cli, "vm", "key", name, "grave", "space")
        var text = ""
        #expect(
            try await environment.eventually(timeout: .seconds(10)) {
                text = try recorded(name, in: environment)
                return text == "zy<>|@^"
            }, "\(text)")
        let german = try hooked(name, in: environment)
        let pressed = german.filter { !$0.isUp && !$0.isModifier }
        #expect(pressed.map(\.scanCode) == [0x15, 0x2C, 0x56, 0x56, 0x56, 0x10, 0x29, 0x39], "\(german)")
        #expect(german.allSatisfy { !$0.isInjected }, "keys from the USB keyboard: \(german)")

        // Japanese: ¥ and ろ need the 106/109 hardware layout, which Settings sets through i8042prt's values; win32k
        // reads them for USB keyboards too, from the next start.
        try setsTheJapaneseHardwareLayout(true, of: name, in: environment)
        try await restartsAndSignsIn(run)
        try await records(name, layout: "00000411", in: environment)
        try environment.run(environment.cli, "vm", "key", name, "lang2", "shift+intl-yen", "shift+intl-ro")
        #expect(
            try await environment.eventually(timeout: .seconds(10)) {
                text = try recorded(name, in: environment)
                return text == "|_"
            }, "\(text)")
        try environment.run(
            environment.cli, "vm", "key", name, "intl-yen", "intl-ro", "convert", "non-convert", "kana-mode",
            "intl-backslash", "keypad-comma", "lang1")
        try await Task.sleep(for: .seconds(1))
        let japanese = try hooked(name, in: environment)
        let downs = japanese.filter { !$0.isUp && !$0.isModifier }
        // LANG2 and LANG1 give IME off and on, the ones before them the keys of their places: kbd106's VK_OEM_5,
        // VK_OEM_102, VK_CONVERT and VK_NONCONVERT, then カタカナ/ひらがな, the ISO key and the keypad's comma.
        #expect(
            downs.map(\.scanCode) == [0xF1, 0x7D, 0x73, 0x7D, 0x73, 0x79, 0x7B, 0x70, 0x56, 0x7E, 0xF2], "\(japanese)")
        let virtualKeys = Dictionary(
            downs.map { ($0.scanCode, $0.virtualKey) }, uniquingKeysWith: { first, _ in first })
        #expect(virtualKeys[0x7D] == 0xDC && virtualKeys[0x73] == 0xE2, "\(japanese)")
        #expect(virtualKeys[0x79] == 0x1C && virtualKeys[0x7B] == 0x1D, "\(japanese)")
        #expect(
            japanese.contains { $0.virtualKey == 0x1A } && japanese.contains { $0.virtualKey == 0x16 }, "\(japanese)")
        #expect(japanese.allSatisfy { !$0.isInjected }, "\(japanese)")

        // The steps after this one type on the US hardware layout.
        try setsTheJapaneseHardwareLayout(false, of: name, in: environment)
        try await restartsAndSignsIn(run)
    }

    // Starts the recorder on the desktop, puts the focus in its text box and waits until `layout` is active there.
    func records(_ name: String, layout: String, in environment: IntegrationEnvironment) async throws {
        // A recorder left by a run that stopped before its restart would take the keys too.
        _ = try environment.guestOutput(
            name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command",
            "Get-Process powershell | ? MainWindowTitle -eq 'OSMates keys' | Stop-Process -Force")
        _ = try environment.guestOutput(
            name, "cmd.exe", "/c", "del /q \(Self.recordedText) \(Self.recordedHook) 2>nul & exit 0")
        _ = try detach(
            name, ["--desktop"],
            [
                "powershell.exe", "-NoProfile", "-STA", "-ExecutionPolicy", "Bypass", "-File", Self.recorderPath,
                "-Layout", layout, "-Text", Self.recordedText, "-Hook", Self.recordedHook,
            ], in: environment)
        #expect(
            try await environment.eventually(timeout: .seconds(60)) {
                try environment.guestOutput(
                    name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command",
                    "@(Get-Process powershell | ? MainWindowTitle -eq 'OSMates keys').Count") == "1"
            }, "the recorder's window")
        // The recorder activates its layout once its form has the foreground, which it may get only from a click.
        // The form fills the screen, so any point is its text box.
        let language = layout.suffix(4)
        var active = ""
        for _ in 1...3 where !active.hasSuffix(language) {
            try environment.run(environment.cli, "vm", "click", name, "200", "400")
            _ = try await environment.eventually(timeout: .seconds(10)) {
                active = try hookLog(name, in: environment).last { $0.hasPrefix("layout ") } ?? ""
                return active.hasSuffix(language)
            }
        }
        #expect(active.hasSuffix(language), "the recorder's layout: \(active)")
    }

    // The file's bytes: the console's code page would mangle what is not ASCII, and guestOutput's trim the text's own
    // spaces.
    func recorded(_ name: String, in environment: IntegrationEnvironment) throws -> String {
        let encoded = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "if (Test-Path \(Self.recordedText)) { $b = Get-Content -Raw -Encoding Byte \(Self.recordedText); "
                + "if ($b) { [Convert]::ToBase64String([byte[]]$b) } }")
        return String(decoding: try #require(Data(base64Encoded: encoded), "\(encoded)"), as: UTF8.self)
    }

    // The keys the recorder's hook saw, and the layouts its form had in the foreground.
    func hookLog(_ name: String, in environment: IntegrationEnvironment) throws -> [String] {
        try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command", "Get-Content \(Self.recordedHook)"
        ).split(whereSeparator: \.isNewline).map(String.init)
    }

    func hooked(_ name: String, in environment: IntegrationEnvironment) throws -> [HookedKey] {
        try hookLog(name, in: environment).compactMap { line in
            let fields = line.split(separator: " ").compactMap { Int($0, radix: 16) }
            guard fields.count == 3 else { return nil }
            return HookedKey(virtualKey: fields[0], scanCode: fields[1], flags: fields[2])
        }
    }

    func hasTheJapaneseHardwareLayout(_ name: String, in environment: IntegrationEnvironment) throws -> Bool {
        try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "(Get-ItemProperty 'HKLM:\\SYSTEM\\CurrentControlSet\\Services\\i8042prt\\Parameters' "
                + "-ErrorAction SilentlyContinue).'LayerDriver JPN'") == "kbd106.dll"
    }

    func setsTheJapaneseHardwareLayout(_ isOn: Bool, of name: String, in environment: IntegrationEnvironment) throws {
        let key = "HKLM\\SYSTEM\\CurrentControlSet\\Services\\i8042prt\\Parameters"
        let values: [(String, String, String)] = [
            ("LayerDriver JPN", "REG_SZ", "kbd106.dll"), ("OverrideKeyboardIdentifier", "REG_SZ", "PCAT_106KEY"),
            ("OverrideKeyboardType", "REG_DWORD", "7"), ("OverrideKeyboardSubtype", "REG_DWORD", "2"),
        ]
        for (value, type, data) in values {
            if isOn {
                _ = try environment.guestOutput(
                    name, "reg.exe", "add", key, "/v", value, "/t", type, "/d", data, "/f")
            } else {
                _ = try? environment.guestOutput(name, "reg.exe", "delete", key, "/v", value, "/f")
            }
        }
    }

    // FX-35 (ADR-0066): 1000 printable characters reach Notepad exact at the keyboard's pace, four times through
    // `vm type` and four through MCP's type_text, each typed within 30 seconds. Notepad's spell check drops keys at any
    // pace the probe tried, up to 30 ms, so the step turns it off first.
    func typesIntoNotepad(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        defer { _ = try? environment.exec(name, ["taskkill.exe", "/f", "/im", "Notepad.exe"]) }
        _ = try? environment.exec(name, ["taskkill.exe", "/f", "/im", "Notepad.exe"])
        _ = try environment.exec(
            name, ["explorer.exe", "shell:AppsFolder\\Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"],
            options: ["--desktop"])
        _ = try await notepadsDocument(name, in: environment)
        let spellCheck = try await turnsNotepadsSpellCheckOff(name, in: environment)
        let version = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "(Get-AppxPackage -AllUsers Microsoft.WindowsNotepad).Version")
        print("Notepad \(version), spell check \(spellCheck), host load \(Self.hostLoad()).")
        let texts = [SeededText.printable(count: 1000, seed: 3501), SeededText.printable(count: 1000, seed: 3502)]
        let session = try MCPSession(environment: environment, machine: name)
        defer { session.close() }
        // The session's first change takes the lease and a snapshot of the disks, outside the typing timed.
        _ = try session.call("control_acquire", ["vm": name])
        for trial in 1...8 {
            let text = texts[(trial - 1) % 2]
            let document = try await notepadsDocument(name, in: environment)
            _ = try environment.act(name, document.ref, "set-value", "")
            _ = try environment.act(name, document.ref, "focus")
            let way = trial <= 4 ? "vm type" : "type_text"
            let started = ContinuousClock.now
            if trial <= 4 {
                try environment.run(environment.cli, "vm", "type", name, "--method", "keys", text)
            } else {
                let result = try session.call("type_text", ["vm": name, "text": text, "method": "keys"])
                #expect(result["isError"] as? Bool != true, "\(result)")
            }
            let took = ContinuousClock.now - started
            let typed = try await settledText(of: document, in: name, environment: environment)
            print(
                "Trial \(trial), \(way): typed in \(took), \(typed == text ? "exact" : "not exact"), host load "
                    + "\(Self.hostLoad()).")
            #expect(took < InputAction.maximumTypingDuration, "trial \(trial) through \(way) took \(took)")
            #expect(typed == text, "trial \(trial) through \(way): \(Self.firstDifference(typed, text))")
        }
    }

    // Notepad's document, once its window shows it.
    func notepadsDocument(_ name: String, in environment: IntegrationEnvironment) async throws
        -> AccessibilityElement
    {
        var document: AccessibilityElement?
        _ = try await environment.eventually(timeout: .seconds(30)) {
            document = try environment.elements(of: name).tree.window(of: "Notepad.exe")?.first {
                $0.role == .document && $0.actions.contains(.setValue)
            }
            return document != nil
        }
        return try #require(document, "Notepad's document")
    }

    // Through Notepad's Settings page, whose Spell check switch is a toggle button of that name; Back returns to the
    // document. Says what the switch was.
    func turnsNotepadsSpellCheckOff(_ name: String, in environment: IntegrationEnvironment) async throws -> String {
        func notepad() throws -> ArraySlice<AccessibilityElement> {
            try environment.elements(of: name, ["--offscreen"]).tree.window(of: "Notepad.exe") ?? []
        }
        // Notepad may have just started.
        var button: AccessibilityElement?
        _ = try await environment.eventually(timeout: .seconds(30)) {
            button = try notepad().first {
                $0.role == .button && $0.name == "Settings" && $0.actions.contains(.invoke)
            }
            return button != nil
        }
        let settings = try #require(button, "Notepad's Settings button")
        _ = try environment.act(name, settings.ref, "invoke")
        var toggle: AccessibilityElement?
        _ = try await environment.eventually(timeout: .seconds(15)) {
            toggle = try notepad().first {
                $0.role == .button && $0.name == "Spell check" && $0.actions.contains(.toggle)
            }
            return toggle != nil
        }
        let spellCheck = try #require(toggle, "Notepad's Spell check switch")
        let wasOn = spellCheck.states.contains(.checked)
        if wasOn {
            _ = try environment.act(name, spellCheck.ref, "toggle")
        }
        let off = try await environment.eventually(timeout: .seconds(10)) {
            try notepad().contains {
                $0.name == "Spell check" && $0.actions.contains(.toggle) && !$0.states.contains(.checked)
            }
        }
        #expect(off, "Notepad's Spell check is still on")
        let back = try #require(
            try notepad().first { $0.role == .button && $0.name == "Back" && $0.actions.contains(.invoke) },
            "the Settings page's Back button")
        _ = try environment.act(name, back.ref, "invoke")
        return wasOn ? "turned off" : "already off"
    }

    // The document's text once it has stood still for 2 seconds, at most a minute after typing.
    func settledText(of document: AccessibilityElement, in name: String, environment: IntegrationEnvironment)
        async throws -> String
    {
        func text() throws -> String {
            let window = try environment.elements(of: name).tree.window(of: "Notepad.exe")
            return window?.first { $0.role == .document && $0.name == document.name }?.value ?? ""
        }
        var last = try text()
        var since = ContinuousClock.now
        let deadline = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < deadline, ContinuousClock.now - since < .seconds(2) {
            try await Task.sleep(for: .milliseconds(500))
            let now = try text()
            if now != last {
                last = now
                since = .now
            }
        }
        return last
    }

    static func hostLoad() -> String {
        var loads = [Double](repeating: 0, count: 3)
        guard getloadavg(&loads, 3) == 3 else { return "unknown" }
        return loads.map { String(format: "%.2f", $0) }.joined(separator: " ")
    }

    static func firstDifference(_ typed: String, _ sent: String) -> String {
        let (typed, sent) = (Array(typed), Array(sent))
        let index =
            zip(typed, sent).enumerated().first { $0.element.0 != $0.element.1 }?.offset
            ?? min(typed.count, sent.count)
        let from = max(0, index - 10)
        return "\(typed.count) of \(sent.count) characters arrived; the first difference is at \(index): typed "
            + "\"\(String(typed[from..<min(typed.count, index + 20)]))\", sent "
            + "\"\(String(sent[from..<min(sent.count, index + 20)]))\""
    }

    // `vm stop` returns once the guest was asked; the start waits for the stop. FX-14: the first sign-in after a cold
    // boot can lose the password, which the runner's sign-in tries again.
    func restartsAndSignsIn(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        try environment.run(environment.cli, "vm", "stop", name)
        try await run.waitUntilStopped()
        try await run.startsAlone(name, "--wait", "agent")
        #expect(
            try await environment.eventually(timeout: .seconds(300)) {
                try environment.run(environment.cli, "vm", "info", name).contains("Screen: the login screen shows")
            }, "the login screen")
        try await run.showsTheDesktop()
    }
}
