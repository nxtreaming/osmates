import Foundation
import OSMatesDomain
import Testing

// WG-08: the controls of the user's windows through UI Automation, read and acted on with the CLI (ADR-0058).
extension IntegrationTests.Windows {
    struct ElementRead {
        var tree: AccessibilityTree
        var roundTrip: Duration
    }

    func elements(
        _ name: String, _ options: [String] = [], in environment: IntegrationEnvironment
    ) throws -> ElementRead {
        let started = ContinuousClock.now
        let output = try IntegrationEnvironment.run(environment.cli, ["vm", "elements", name, "--json"] + options)
        let tree = try JSONDecoder().decode(AccessibilityTree.self, from: Data(output.utf8))
        return ElementRead(tree: tree, roundTrip: ContinuousClock.now - started)
    }

    // The elements of the first root whose app is `app`, up to the next root.
    static func window(of app: String, in tree: AccessibilityTree) -> ArraySlice<AccessibilityElement>? {
        guard
            let start = tree.elements.firstIndex(where: {
                $0.depth == 0 && $0.app?.caseInsensitiveCompare(app) == .orderedSame
            })
        else { return nil }
        let end = tree.elements[(start + 1)...].firstIndex { $0.depth == 0 } ?? tree.elements.endIndex
        return tree.elements[start..<end]
    }

    static func printed(_ read: ElementRead, _ what: String) {
        let tree = read.tree
        print(
            "\(what): \(tree.listed) listed of \(tree.walked) walked, scope \(tree.scope.rawValue), truncated "
                + "\(tree.truncation?.rawValue ?? "no"), \(tree.elapsed) in the guest, \(read.roundTrip) through the CLI."
        )
    }

    func act(
        _ name: String, _ ref: String, _ action: String, _ value: String? = nil, in environment: IntegrationEnvironment
    )
        throws -> String
    {
        try IntegrationEnvironment.run(environment.cli, ["vm", "act", name, ref, action] + (value.map { [$0] } ?? []))
    }

    // A line of OCR text inside an element's box.
    func reads(_ text: String, inside box: ElementBox, of name: String, in environment: IntegrationEnvironment) throws
        -> Bool
    {
        let lines = try JSONDecoder().decode(
            [ScreenText].self, from: Data(environment.run(environment.cli, "vm", "text", name, "--json").utf8))
        return lines.contains { line in
            line.text.contains(text) && line.x >= box.x && line.y >= box.y && line.x + line.width <= box.x + box.width
                && line.y + line.height <= box.y + box.height
        }
    }

    // A form whose thread sleeps once it shows, in a process that turns ghosting off, so Windows keeps it as it is.
    // Start-Sleep would not do: its wait on the form's thread answers sent messages.
    static let hungForm = """
        Add-Type -AssemblyName System.Windows.Forms; \
        Add-Type -Namespace OSMates -Name Ghosting -MemberDefinition \
        '[DllImport("user32.dll")] public static extern void DisableProcessWindowsGhosting();'; \
        [OSMates.Ghosting]::DisableProcessWindowsGhosting(); $f = New-Object Windows.Forms.Form; \
        $f.Text = 'WG-08 hung form'; $f.Add_Shown({ [Threading.Thread]::Sleep(30000) }); [Windows.Forms.Application]::Run($f)
        """

    func checksTheElements(_ name: String, in environment: IntegrationEnvironment) async throws {
        let resized = try environment.run(environment.cli, "vm", "resize", name, "2880x1800", "--scale", "2")
        #expect(resized.hasPrefix("Verified"), "\(resized)")
        defer {
            _ = try? environment.exec(name, ["taskkill.exe", "/f", "/im", "Notepad.exe"])
            _ = try? environment.exec(name, ["taskkill.exe", "/f", "/im", "SystemSettings.exe"])
            _ = try? environment.run(environment.cli, "vm", "resize", name, "2560x1600", "--scale", "2")
        }
        // AG-06 leaves a Notepad open with what it pasted.
        _ = try? environment.exec(name, ["taskkill.exe", "/f", "/im", "Notepad.exe"])

        // Notepad: its document takes the value, which the next read and the screen show inside its box.
        // notepad.exe as the job's own program leaves no Notepad running, so the shell starts it.
        _ = try environment.exec(
            name, ["explorer.exe", "shell:AppsFolder\\Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"],
            options: ["--desktop"])
        // Notepad's window shows, titled "Notepad", before its document.
        var read = try elements(name, in: environment)
        var editor: AccessibilityElement?
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                read = try elements(name, in: environment)
                editor = Self.window(of: "Notepad.exe", in: read.tree)?.first {
                    $0.role == .document && $0.actions.contains(.setValue)
                }
                return editor != nil
            }, "no document of Notepad.exe: \(read.tree.elements.prefix(5))")
        Self.printed(read, "Notepad's tree")
        #expect(read.tree.truncation == nil, "\(read.tree.truncation?.rawValue ?? "")")
        let document = try #require(editor, "Notepad's document")
        // Notepad brings back what a killed Notepad held, so each run writes its own text.
        let text = "Xin chào OSMates \(UUID().uuidString.prefix(8))"
        let set = try act(name, document.ref, "set-value", text, in: environment)
        #expect(set.hasPrefix("Verified"), "\(set)")
        let after = try elements(name, in: environment)
        let written = try #require(
            Self.window(of: "Notepad.exe", in: after.tree)?.first { $0.role == .document && $0.name == document.name })
        #expect(written.value == text, "\(written.value ?? "no value")")
        let box = try #require(written.box)
        #expect(
            try await environment.eventually(timeout: .seconds(10)) {
                try reads("OSMates", inside: box, of: name, in: environment)
            }, "OCR inside \(box)")

        // Settings, an ApplicationFrameHost frame around SystemSettings.exe's window.
        _ = try environment.exec(name, ["explorer.exe", "ms-settings:"], options: ["--desktop"])
        var navigation: AccessibilityElement?
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                read = try elements(name, in: environment)
                navigation = read.tree.elements.first { $0.role == .listitem && $0.name == "Bluetooth & devices" }
                return navigation != nil
            }, "no navigation item of Settings: \(read.tree.elements.prefix(5))")
        Self.printed(read, "Settings' tree")
        #expect(read.tree.scope == .focused && read.tree.truncation != .time)
        #expect(read.tree.elapsed < AccessibilityLimits.defaultTimeout)
        let item = try #require(navigation, "the navigation item")
        let invoked = try act(name, item.ref, "invoke", in: environment)
        #expect(invoked.contains("SelectionItem"), "\(invoked)")
        #expect(
            try await environment.eventually(timeout: .seconds(10)) {
                try elements(name, in: environment).tree.elements.contains {
                    $0.role == .listitem && $0.name == item.name && $0.states.contains(.selected)
                }
            }, "the item is not selected")

        read = try elements(name, in: environment)
        let search = try #require(
            read.tree.elements.first { $0.role == .textbox && $0.name.hasPrefix("Search box") }, "the search box")
        let setSearch = try act(name, search.ref, "set-value", "display", in: environment)
        #expect(setSearch.hasPrefix("Verified"), "\(setSearch)")
        read = try elements(name, in: environment)
        let searched = try #require(read.tree.elements.first { $0.role == .textbox && $0.name == search.name })
        #expect(searched.value == "display")
        let searchBox = try #require(searched.box)
        #expect(
            try await environment.eventually(timeout: .seconds(10)) {
                try reads("display", inside: searchBox, of: name, in: environment)
            }, "OCR inside \(searchBox)")

        // A click at the centre of the box focuses it: the box is in display pixels at scale 2.
        try environment.run(environment.cli, "vm", "key", name, "esc")
        let selected = try #require(
            read.tree.elements.first { $0.role == .listitem && $0.name == item.name && $0.actions.contains(.focus) })
        _ = try act(name, selected.ref, "focus", in: environment)
        #expect(
            try elements(name, in: environment).tree.elements.first { $0.name == search.name }?.states.contains(
                .focused)
                == false, "the search box kept the focus")
        let center = searchBox.center
        try environment.run(environment.cli, "vm", "click", name, String(center.x), String(center.y))
        #expect(
            try await environment.eventually(timeout: .seconds(10)) {
                try elements(name, in: environment).tree.elements.first { $0.name == search.name }?.states
                    .contains(.focused) == true
            }, "the click at \(center) did not focus the search box")

        // A closed window's ref is stale.
        _ = try environment.exec(name, ["taskkill.exe", "/f", "/im", "Notepad.exe"])
        try await Task.sleep(for: .seconds(1))
        let stale = environment.failure(["vm", "act", name, document.ref, "focus"])
        #expect(
            stale?.contains("is no longer in the guest's accessibility tree: it is gone.") == true,
            "\(stale ?? "it acted")")

        // A hung window is listed unresponsive in time, and the clipboard answers meanwhile.
        try IntegrationEnvironment.run(environment.cli, ["vm", "clipboard", "write", name], input: "WG-08 clipboard")
        let form = try detach(
            name, ["--desktop"], ["powershell.exe", "-NoProfile", "-STA", "-Command", Self.hungForm], in: environment)
        defer { _ = try? environment.run(environment.cli, "job", "cancel", form) }
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                try environment.guestOutput(
                    name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command",
                    "@(Get-Process powershell | ? MainWindowTitle -eq 'WG-08 hung form').Count") == "1"
            }, "the form")
        try await Task.sleep(for: .seconds(2))
        // The tree goes first, and the clipboard is read while the guest walks it.
        let started = ContinuousClock.now
        let reading = Task.detached {
            let read = try elements(name, ["--scope", "screen", "--offscreen", "--timeout", "5"], in: environment)
            return (read, ContinuousClock.now)
        }
        try await Task.sleep(for: .milliseconds(300))
        let clipboard = try environment.run(environment.cli, "vm", "clipboard", "read", name)
        let clipboardAnswered = ContinuousClock.now
        let (hung, treeAnswered) = try await reading.value
        Self.printed(hung, "The screen with a hung window")
        print("The clipboard answered after \(clipboardAnswered - started), the tree after \(treeAnswered - started).")
        #expect(hung.roundTrip < .seconds(8), "\(hung.roundTrip)")
        let root = try #require(hung.tree.elements.first { $0.depth == 0 && $0.name == "WG-08 hung form" })
        #expect(root.states.contains(.unresponsive) && root.isCut, "\(root)")
        #expect(clipboard == "WG-08 clipboard")
        #expect(clipboardAnswered < treeAnswered, "the clipboard waited for the tree")
        try environment.run(environment.cli, "job", "cancel", form)

        // A User Account Control prompt answers -32008 with its own error; the elevated window is then denied.
        let start = try environment.lastEvent(of: name)
        let elevating = try detach(
            name, ["--desktop"],
            ["powershell.exe", "-NoProfile", "-Command", "Start-Process winver.exe -Verb RunAs; Start-Sleep 120"],
            in: environment)
        defer { _ = try? environment.run(environment.cli, "job", "cancel", elevating) }
        try #require(try await consentShows(after: start, in: name, environment) != nil, "no prompt")
        let prompt = environment.failure(["vm", "elements", name])
        #expect(prompt?.contains("A User Account Control prompt shows in the guest") == true, "\(prompt ?? "it read")")
        try environment.run(environment.cli, "vm", "key", name, "alt+y")
        var denied: AccessibilityElement?
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                let tree = try elements(name, ["--scope", "screen"], in: environment).tree
                denied = Self.window(of: "winver.exe", in: tree)?.first
                return denied != nil
            }, "no window of winver.exe")
        let winver = try #require(denied)
        print("The elevated window: \(winver.name), states \(winver.states), app \(winver.app ?? "none").")
        #expect(winver.states.contains(.denied) && winver.isCut)
        let screen = try elements(name, ["--scope", "screen"], in: environment).tree
        #expect(Self.window(of: "winver.exe", in: screen)?.count == 1, "the denied window has no listed children")
        try environment.run(environment.cli, "job", "cancel", elevating)
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                !(try isRunning("winver.exe", in: name, environment))
            }, "the elevated program outlived its job")
    }
}
