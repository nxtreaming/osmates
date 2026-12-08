import Foundation
import OSMatesDomain
import Testing

// ADR-0146: Xfce's Thunar, Settings Manager, Session and Startup's autostart list and Firefox ESR over AT-SPI
// on X11, a GTK 3 window's boxes on Omarchy's Hyprland, and GNOME's and KDE's Wayland trees with the boxes their
// desktops place; one guest at a time, using the desktop test configurations.
extension IntegrationTests.LinuxDesktop {
    static let reads = 10
    // OCR lines run up to 3 pixels wider than a label's own allocation.
    static let slack = 4

    static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        return sorted.isEmpty ? 0 : sorted[sorted.count / 2]
    }

    // A line of OCR text without one leading token that has no letters, as OCR reads an icon beside a label.
    static func words(of line: ScreenText) -> String {
        let tokens = line.text.split(separator: " ", maxSplits: 1)
        if tokens.count == 2, !tokens[0].contains(where: \.isLetter) {
            return String(tokens[1])
        }
        return line.text
    }

    // procps' pkill -x compares the 15 characters Linux keeps of a process name, in any case (Thunar's daemon is
    // `Thunar`); a longer name goes by its command line, bracketed so that the shell running pkill does not match.
    static func pkill(_ program: String, signal: String? = nil) -> String {
        let options = (signal.map { "-\($0) " } ?? "") + "-u \(account)"
        return program.count <= 15
            ? "pkill \(options) -i -x \(program)"
            : "pkill \(options) -f '[\(program.prefix(1))]\(program.dropFirst())'"
    }

    static func holds(_ box: ElementBox, _ line: ScreenText) -> Bool {
        line.x >= box.x - slack && line.y >= box.y - slack && line.x + line.width <= box.x + box.width + slack
            && line.y + line.height <= box.y + box.height + slack
    }

    // Every OCR line inside the read window's box that equals a listed name lies in that element's box; the names
    // compared. Lines outside the window, as the panel's user menu and the taskbar's buttons, name other things.
    func namesInsideTheirBoxes(of name: String, in environment: IntegrationEnvironment) throws -> (Int, [String]) {
        let tree = try environment.elements(of: name).tree
        guard let window = tree.elements.first?.box else { return (0, []) }
        let lines = try environment.screenLines(of: name)
        var compared = 0
        var outside: [String] = []
        for line in lines where Self.holds(window, line) {
            let text = Self.words(of: line)
            let named = tree.elements.filter { $0.name == text && $0.box != nil }
            guard !named.isEmpty else { continue }
            compared += 1
            if !named.contains(where: { Self.holds($0.box!, line) }) {
                outside.append("\(text) at \(line.x),\(line.y) \(line.width)x\(line.height)")
            }
        }
        return (compared, outside)
    }

    // The same with each OCR line's centre in its element's box: OCR's box of a check button's line takes in the glyph
    // it reads for the check mark, a few pixels past the button.
    func namesOnTheirBoxes(of name: String, in environment: IntegrationEnvironment) throws -> (Int, [String]) {
        let tree = try environment.elements(of: name).tree
        guard let window = tree.elements.first?.box else { return (0, []) }
        var compared = 0
        var off: [String] = []
        for line in try environment.screenLines(of: name) where Self.holds(window, line) {
            let text = Self.words(of: line)
            let named = tree.elements.compactMap { $0.name == text ? $0.box : nil }
            guard !named.isEmpty else { continue }
            compared += 1
            if !named.contains(where: { Self.centred($0, line) }) {
                off.append("\(text) at \(line.x),\(line.y) \(line.width)x\(line.height)")
            }
        }
        return (compared, off)
    }

    static func centred(_ box: ElementBox, _ line: ScreenText) -> Bool {
        let (x, y) = (line.x + line.width / 2, line.y + line.height / 2)
        return x >= box.x && x <= box.x + box.width && y >= box.y && y <= box.y + box.height
    }

    func waitForWindow(
        of app: String, on name: String, in environment: IntegrationEnvironment, timeout: Duration = .seconds(5)
    ) async throws -> ElementRead? {
        var read: ElementRead?
        _ = try await environment.eventually(timeout: timeout, every: .milliseconds(500)) {
            read = try? environment.elements(of: name)
            return read?.tree.elements.first?.app?.caseInsensitiveCompare(app) == .orderedSame
        }
        return read
    }

    func element(_ name: String, in read: ElementRead) throws -> AccessibilityElement {
        try #require(read.tree.elements.first { $0.name == name }, "no element named \(name)")
    }

    // The focused window read 10 times; the log prints its counts and medians.
    func measure(_ window: String, on name: String, in environment: IntegrationEnvironment) throws -> [ElementRead] {
        var series: [ElementRead] = []
        for _ in 0..<Self.reads {
            series.append(try environment.elements(of: name))
        }
        print(
            "Desktop accessibility \(window): \(series[0].tree.listed) listed of \(series[0].tree.walked) walked; medians of "
                + "\(Self.reads) reads \(Self.median(series.map { Double($0.elapsed.count) })) ms in the guest, "
                + "\(Self.median(series.map { Self.milliseconds($0.roundTrip) })) ms through the CLI.")
        return series
    }

    // MARK: - Xfce on X11

    func checkTheTree(of name: String, in environment: IntegrationEnvironment) async throws {
        let home = "/home/\(Self.account)"
        _ = try desktop(name, "mkdir -p ~/folders/alpha ~/folders/beta", in: environment)
        _ = try desktop(
            name, "xfconf-query -c thunar -p /last-view -n -t string -s ThunarDetailsView", in: environment)
        _ = try environment.detach(name, ["thunar", "\(home)/folders"], options: ["--desktop"])
        defer { _ = try? guest(name, Self.pkill("thunar"), in: environment) }
        let read = try #require(
            try await waitForWindow(of: "thunar", on: name, in: environment), "Thunar's window first within 5 s")
        print(read.summary("Desktop accessibility Thunar's tree"))
        let window = try #require(read.tree.elements.first)
        #expect(window.name == "folders - Thunar", "\(window.name)")
        for folder in ["alpha", "beta"] {
            let found = read.tree.elements.filter { $0.name == folder }
            #expect(found.count == 1, "\(folder): \(found)")
            #expect(found.first.map { [.invoke, .select].allSatisfy($0.actions.contains) } == true, "\(found)")
        }
        #expect(read.tree.displayWidth == 1280 && read.tree.displayHeight == 800)

        _ = try measure("Thunar", on: name, in: environment)
        let (thunarNames, thunarOutside) = try namesInsideTheirBoxes(of: name, in: environment)
        #expect(thunarOutside.isEmpty, "\(thunarOutside)")

        let beta = try element("beta", in: read)
        let selected = try environment.act(name, beta.ref, "select")
        #expect(selected.hasPrefix("Verified"), "\(selected)")
        let after = try environment.elements(of: name)
        #expect(try element("beta", in: after).states.contains(.selected))
        let again = try environment.act(name, try element("beta", in: after).ref, "select")
        #expect(again.contains("shows no change"), "\(again)")
        let refused = environment.failure(["vm", "act", name, try element("alpha", in: after).ref, "toggle"])
        #expect(refused?.contains("it takes invoke, select") == true, "\(refused ?? "it toggled")")
        // beta stays selected: Thunar opens the selected rows, so the invoke gives alpha the cursor first.
        let invoked = try environment.act(name, try element("alpha", in: after).ref, "invoke")
        let opened = try await environment.eventually(timeout: .seconds(5)) {
            try environment.elements(of: name).tree.elements.first?.name == "alpha - Thunar"
        }
        #expect(opened, "alpha opens: \(invoked)")
        if !opened {
            environment.keepTheScreen(of: name, as: "thunar-alpha")
        }
        let parent = try environment.elements(of: name).tree.elements.first { $0.name == "Open Parent" }
        if let parent {
            _ = try environment.act(name, parent.ref, "invoke")
            #expect(
                try await environment.eventually(timeout: .seconds(5)) {
                    try environment.elements(of: name).tree.elements.first?.name == "folders - Thunar"
                }, "back in folders")
        } else {
            Issue.record("Thunar's Open Parent button")
        }

        let session = try MCPSession(environment: environment, machine: name)
        defer { session.close() }
        try await LeanElementReads(environment: environment, machine: name, session: session).check("thunar") {
            tree in
            let alpha = try #require(tree.elements.first { $0.name == "alpha" })
            _ = try environment.act(name, alpha.ref, "select")
            return { changes in changes.entries.contains { $0.element.name == "alpha" } }
        }
        // Closed, so that the screen's OCR holds no line of Thunar's window beside Settings Manager's boxes.
        _ = try guest(name, Self.pkill("thunar"), in: environment)

        let settingsNames = try await checkTheSettingsManager(of: name, session: session, in: environment)
        #expect(thunarNames + settingsNames >= 10, "\(thunarNames) and \(settingsNames) names compared")
        try await checkTheOtherActions(of: name, in: environment)
        try await checkTheErrors(of: name, in: environment)
    }

    // Returns how many OCR names it compared with their boxes.
    func checkTheSettingsManager(of name: String, session: MCPSession, in environment: IntegrationEnvironment)
        async throws -> Int
    {
        _ = try environment.detach(name, ["xfce4-settings-manager"], options: ["--desktop"])
        defer { _ = try? guest(name, Self.pkill("xfce4-settings-manager"), in: environment) }
        let read = try #require(
            try await waitForWindow(of: "xfce4-settings-manager", on: name, in: environment),
            "Settings Manager's tree within 5 s")
        print(read.summary("Desktop accessibility Settings Manager's tree"))
        let series = try measure("Settings Manager", on: name, in: environment)
        // The tree used by ElementReadBudgetTests beside Thunar's.
        Attachment.record(series[0].json, named: "\(name)-xfce4-settings-manager-full.json")
        for item in ["Appearance", "Mouse and Touchpad", "Display"] {
            #expect(!read.tree.elements.contains { $0.name == item }, "exo's icon view lists \(item)")
        }
        let (compared, outside) = try namesInsideTheirBoxes(of: name, in: environment)
        #expect(outside.isEmpty, "\(outside)")

        let search = try #require(
            read.tree.elements.first { $0.role == .textbox && $0.actions.contains(.setValue) }, "the search field")
        let set = try environment.act(name, search.ref, "set-value", "mouse")
        #expect(set.hasPrefix("Verified"), "\(set)")
        let after = try environment.elements(of: name)
        #expect(after.tree.elements.first { $0.role == .textbox && $0.name == search.name }?.value == "mouse")
        #expect(
            try await environment.eventually(timeout: .seconds(5)) {
                let text = try environment.screenText(of: name)
                return text.contains("Mouse and") && text.contains("Touchpad") && !text.contains("Appearance")
            }, "the filter on the screen")

        let help = try element("Help", in: after)
        for target in [help.name, search.name] {
            let ref = try element(target, in: try environment.elements(of: name)).ref
            let focused = try environment.act(name, ref, "focus")
            #expect(focused.hasPrefix("Verified"), "\(target): \(focused)")
            let marked = try environment.elements(of: name).tree.elements.filter { $0.states.contains(.focused) }
            #expect(marked.map(\.name) == [target], "\(marked.map(\.name))")
        }

        // An agent's calls through MCP, with boxes in the screenshot's pixels.
        let listing = try session.call(
            "screen_elements", ["vm": name, "coordinate_space": "screenshot", "screenshot_width": 640])
        #expect(listing["isError"] as? Bool != true, "\(MCPSession.text(of: listing))")
        #expect(MCPSession.text(of: listing).contains("<guest-data"), "the guest's text is marked")
        let field = try #require(
            try environment.elements(of: name).tree.elements.first { $0.role == .textbox && $0.name == search.name })
        let acted = try session.call(
            "element_action", ["vm": name, "ref": field.ref, "action": "set_value", "value": "display"])
        #expect(MCPSession.text(of: acted).hasPrefix("Verified"), "\(MCPSession.text(of: acted))")
        return compared
    }

    func checkTheOtherActions(of name: String, in environment: IntegrationEnvironment) async throws {
        try await checkTheToggleCell(of: name, in: environment)
        try await checkTheTreePane(of: name, in: environment)

        let page = "/home/\(Self.account)/scroll-page.html"
        try environment.run(
            environment.cli, "vm", "copy", Self.fixtures.appending(path: "scroll-page.html").path, "\(name):\(page)",
            "--owner", Self.account)
        _ = try environment.detach(name, ["firefox-esr", "--new-window", "file://\(page)"], options: ["--desktop"])
        defer { _ = try? guest(name, "pkill -f firefox-esr", in: environment) }
        var far: AccessibilityElement?
        _ = try await environment.eventually(timeout: .seconds(30)) {
            far = try environment.elements(of: name, ["--offscreen"]).tree.elements.first {
                $0.name == "Far button"
            }
            return far != nil
        }
        let button = try #require(far, "Firefox's far button, read with --offscreen")
        #expect(button.actions.contains(.scrollIntoView))
        let scrolled = try environment.act(name, button.ref, "scroll-into-view")
        #expect(scrolled.hasPrefix("Verified"), "\(scrolled)")
        let shown = try environment.elements(of: name).tree.elements.first { $0.name == "Far button" }
        let box = try #require(shown?.box, "a box after the scroll")
        #expect(box.y >= 0 && box.y + box.height <= 800)
        let screen = try environment.elements(of: name, ["--scope", "screen", "--elements", "2000"]).tree
        let others = Self.notOf("firefox-esr", listing: .scrollIntoView, in: screen.elements)
        #expect(others.isEmpty, "only Gecko lists scroll_into_view: \(others)")
        let handMade = [
            AccessibilityElement(ref: "aaaaa1", depth: 0, role: .window, native: "frame", name: "", app: "thunar"),
            AccessibilityElement(
                ref: "aaaaa2", depth: 1, role: .button, native: "push button", name: "Back", actions: [.scrollIntoView]),
            AccessibilityElement(ref: "aaaaa3", depth: 0, role: .window, native: "frame", name: "", app: "firefox-esr"),
            AccessibilityElement(
                ref: "aaaaa4", depth: 1, role: .button, native: "push button", name: "far", actions: [.scrollIntoView]),
        ]
        #expect(Self.notOf("firefox-esr", listing: .scrollIntoView, in: handMade) == ["thunar push button Back"])
    }

    // An element names its app only where it differs from its parent's: the others take their nearest ancestor's.
    static func notOf(_ app: String, listing action: ElementActionKind, in elements: [AccessibilityElement])
        -> [String]
    {
        var ancestors: [(depth: Int, app: String?)] = []
        var found: [String] = []
        for element in elements {
            while let last = ancestors.last, last.depth >= element.depth {
                ancestors.removeLast()
            }
            let own = element.app ?? ancestors.last?.app
            ancestors.append((element.depth, own))
            if element.actions.contains(action), own != app {
                found.append("\(own ?? "no app") \(element.native) \(element.name)")
            }
        }
        return found
    }

    // GTK 3's toggle cell, in the autostart list of Session and Startup: GTK runs its AT-SPI 'toggle' as the row's
    // activate, so it lists no toggle and reads checked or not. GTK's own way works: focus puts the view's cursor on
    // it, and Space toggles it. Each toggle writes ~/.config/autostart, and the second puts the entry back. A GTK 3
    // check button still takes toggle: Prompt on logout, on the General tab, is toggled and back. zenity's GTK 4 check
    // box lists no action (the known issue).
    func checkTheToggleCell(of name: String, in environment: IntegrationEnvironment) async throws {
        _ = try environment.detach(
            name, ["zenity", "--list", "--checklist", "--column", "Pick", "--column", "Name", "FALSE", "one"],
            options: ["--desktop"])
        if let zenity = try await waitForWindow(of: "zenity", on: name, in: environment) {
            let boxes = zenity.tree.elements.filter { $0.role == .checkbox }
            print("Desktop accessibility zenity's GTK 4 check boxes: \(boxes.map { "\($0.name) \($0.actions)" })")
            #expect(boxes.allSatisfy { !$0.actions.contains(.toggle) }, "\(boxes)")
            #expect(zenity.tree.elements.allSatisfy { $0.box == nil }, "GTK 4 gives no box")
        }
        _ = try? guest(name, Self.pkill("zenity"), in: environment)

        _ = try environment.detach(name, ["xfce4-session-settings"], options: ["--desktop"])
        defer { _ = try? guest(name, Self.pkill("xfce4-session-settings"), in: environment) }
        let settings = try #require(
            try await waitForWindow(of: "xfce4-session-settings", on: name, in: environment), "Session and Startup")
        func tab(_ title: String) throws -> AccessibilityElement {
            try #require(
                settings.tree.elements.first { $0.role == .tab && $0.name == title },
                "the \(title) tab among \(settings.tree.elements.filter { $0.role == .tab }.map(\.name))")
        }
        _ = try environment.act(name, try tab("General").ref, "select")
        func promptOnLogout() throws -> AccessibilityElement {
            try element("Prompt on logout", in: try environment.elements(of: name))
        }
        let prompts = try promptOnLogout().states.contains(.checked)
        for (step, expected) in [("check button", !prompts), ("check button back", prompts)] {
            let toggled = try environment.act(name, try promptOnLogout().ref, "toggle")
            #expect(toggled.hasPrefix("Verified"), "\(step): \(toggled)")
            #expect(try promptOnLogout().states.contains(.checked) == expected, "\(step): the read after")
        }

        let shown = try environment.act(name, try tab("Application Autostart").ref, "select")
        #expect(shown.hasPrefix("Verified"), "\(shown)")
        // The first row's unnamed cell, in the first column.
        func toggleCell() throws -> AccessibilityElement {
            let elements = try environment.elements(of: name).tree.elements
            return try #require(
                elements.first { $0.native == "table cell" && $0.name.isEmpty },
                "an autostart row's toggle cell: \(elements.map(\.name))")
        }
        let before = try toggleCell()
        #expect(!before.actions.contains(.toggle) && before.actions.contains(.focus), "\(before.actions)")
        let refused = environment.failure(["vm", "act", name, before.ref, "toggle"])
        #expect(refused?.contains("does not take that action") == true, "\(refused ?? "it toggled")")
        let checked = before.states.contains(.checked)
        for (step, expected) in [("toggle", !checked), ("toggle back", checked)] {
            // The second focus finds the focus there already, which shows no change.
            let focused = try environment.act(name, try toggleCell().ref, "focus")
            #expect(try toggleCell().states.contains(.focused), "\(step): \(focused)")
            try environment.run(environment.cli, "vm", "key", name, "space")
            let read = try await environment.eventually(timeout: .seconds(5)) {
                try toggleCell().states.contains(.checked) == expected
            }
            #expect(read, "\(step): the read after Space")
            if !read {
                environment.keepTheScreen(of: name, as: step.replacingOccurrences(of: " ", with: "-"))
            }
        }
    }

    // Thunar's Tree pane: expand lists File System's folders and collapse takes them away again.
    func checkTheTreePane(of name: String, in environment: IntegrationEnvironment) async throws {
        _ = try desktop(
            name, "xfconf-query -c thunar -p /last-side-pane -n -t string -s ThunarTreePane", in: environment)
        _ = try environment.detach(name, ["thunar", "/home/\(Self.account)/folders"], options: ["--desktop"])
        defer {
            _ = try? guest(name, Self.pkill("thunar"), in: environment)
            _ = try? desktop(name, "xfconf-query -c thunar -p /last-side-pane -s ThunarShortcutsPane", in: environment)
        }
        let thunar = try #require(try await waitForWindow(of: "thunar", on: name, in: environment), "Thunar")
        let root = try element("File System", in: thunar)
        #expect(root.actions.contains(.expand) && root.actions.contains(.collapse), "\(root.actions)")
        if root.states.contains(.expanded) {
            _ = try environment.act(name, root.ref, "collapse")
        }
        // Early in the listing, so that a short pane still shows them.
        let folders = ["dev", "etc"]
        for (action, state) in [("expand", AccessibilityState.expanded), ("collapse", .collapsed)] {
            let ref = try element("File System", in: try environment.elements(of: name)).ref
            let done = try environment.act(name, ref, action)
            #expect(done.hasPrefix("Verified"), "\(action): \(done)")
            let after = try environment.elements(of: name)
            #expect(try element("File System", in: after).states.contains(state), "\(action): File System")
            let listed = folders.filter { folder in after.tree.elements.contains { $0.name == folder } }
            #expect(listed == (action == "expand" ? folders : []), "\(action): \(listed) of \(folders) listed")
        }
    }

    func checkTheErrors(of name: String, in environment: IntegrationEnvironment) async throws {
        _ = try environment.detach(name, ["zenity", "--info", "--text", "Stale dialog"], options: ["--desktop"])
        let dialog = try #require(try await waitForWindow(of: "zenity", on: name, in: environment), "zenity")
        let ref = try #require(dialog.tree.elements.first).ref
        _ = try guest(name, Self.pkill("zenity"), in: environment)
        try await Task.sleep(for: .seconds(1))
        let stale = environment.failure(["vm", "act", name, ref, "focus"])
        #expect(stale?.contains("is no longer in the guest's accessibility tree") == true, "\(stale ?? "it acted")")

        // No greeter and nobody signed in, as in the seconds before the autologin: try again, else restart.
        _ = try guest(name, "systemctl stop lightdm", in: environment)
        // logind may still list the closing session for a moment.
        var nobody: String?
        _ = try await environment.eventually(timeout: .seconds(10), every: .milliseconds(500)) {
            nobody = environment.failure(["vm", "elements", name])
            return nobody?.contains("Nobody is signed in") == true
        }
        #expect(nobody?.contains("Nobody is signed in") == true, "\(nobody ?? "it read")")
        #expect(nobody?.contains("Try again in a few seconds") == true, "\(nobody ?? "it read")")
        #expect(nobody?.contains("Restart the machine") == true, "\(nobody ?? "it read")")
        #expect(nobody?.contains("sign-in") != true, "no sign-in for Linux: \(nobody ?? "")")
        _ = try guest(name, "systemctl start lightdm", in: environment)
        #expect(
            try await environment.eventually(timeout: .seconds(60)) {
                (try? environment.elements(of: name)) != nil
            }, "a read after the sign-in")

        _ = try environment.detach(name, ["thunar", "/home/\(Self.account)/folders"], options: ["--desktop"])
        _ = try environment.detach(name, ["xfce4-settings-manager"], options: ["--desktop"])
        _ = try await waitForWindow(of: "xfce4-settings-manager", on: name, in: environment, timeout: .seconds(10))
        _ = try guest(name, Self.pkill("thunar", signal: "STOP"), in: environment)
        let started = ContinuousClock.now
        let stopped = try environment.elements(of: name, ["--scope", "screen"])
        let took = ContinuousClock.now - started
        _ = try guest(name, Self.pkill("thunar", signal: "CONT"), in: environment)
        print(stopped.summary("Desktop accessibility a stopped Thunar"))
        #expect(
            stopped.tree.elements.contains { $0.app == "thunar" && $0.states.contains(.unresponsive) },
            "Thunar unresponsive")
        #expect(stopped.tree.elements.contains { $0.app == "xfce4-settings-manager" }, "the others read")
        #expect(took < .seconds(3), "\(took) through the CLI; the guest's read within 1 s")
        #expect(stopped.tree.elapsed.duration < .seconds(1), "\(stopped.tree.elapsed)")
        _ = try guest(name, Self.pkill("thunar"), in: environment)

        let screen = try environment.elements(of: name, ["--scope", "screen", "--elements", "2000"]).tree
        let roots = screen.elements.filter { $0.depth == 0 }
        #expect(roots.contains { $0.app == "xfce4-panel" }, "\(roots.map(\.name))")
        print("Desktop accessibility screen roots: \(roots.map { "\($0.app ?? "") \($0.native) \($0.name)" })")
        if let desktop = roots.firstIndex(where: { $0.native == "desktop frame" }) {
            #expect(desktop == roots.count - 1, "desktop frames last")
        }

        let resized = try environment.run(environment.cli, "vm", "resize", name, "1600x900")
        #expect(resized.hasPrefix("Verified") || resized.contains("1600"), "\(resized)")
        let big = try environment.elements(of: name)
        #expect(big.tree.displayWidth == 1600 && big.tree.displayHeight == 900)
        let (compared, outside) = try namesInsideTheirBoxes(of: name, in: environment)
        #expect(compared > 0 && outside.isEmpty, "\(compared): \(outside)")
        try environment.run(environment.cli, "vm", "resize", name, "1280x800")
        _ = try? guest(name, Self.pkill("xfce4-settings-manager"), in: environment)
    }

    // MARK: - Hyprland

    // Omarchy's Hyprland says where each window is, so a GTK 3 window's controls have boxes on their OCR lines: one
    // window alone on its workspace, both tiled windows once a second opens, and the second after the first closes and
    // it moves into its place and after the display changes size; a click on a check button's box checks it, and the
    // open list of a combo box, a popup surface of its own, has its items on their lines. zenity's GTK 4 window has no
    // box.
    func checkTheHyprlandBoxes(of name: String, in environment: IntegrationEnvironment) async throws {
        let script = "/home/\(Self.account)/gtk3-window.py"
        try environment.run(
            environment.cli, "vm", "copy", Self.fixtures.appending(path: "gtk3-window.py").path, "\(name):\(script)",
            "--owner", Self.account)
        defer { _ = try? guest(name, "pkill -u \(Self.account) -f '[g]tk3-window.py'", in: environment) }
        func open(_ title: String) async throws {
            _ = try environment.detach(name, ["python3", script, title], options: ["--desktop"])
            let shown = try await environment.eventually(timeout: .seconds(20)) {
                try environment.elements(of: name).tree.elements.first?.name == title
            }
            #expect(shown, "\(title) has the focus")
        }
        func check(_ step: String) throws {
            let tree = try environment.elements(of: name).tree
            #expect(tree.elements.first?.box != nil, "\(step): the window has a box")
            let (compared, off) = try namesOnTheirBoxes(of: name, in: environment)
            #expect(compared >= 3 && off.isEmpty, "\(step): \(compared) compared, off \(off)")
        }
        try await open("Fruit One")
        try check("one window")
        let pears = try #require(try element("Pears", in: try environment.elements(of: name)).box, "Pears' box")
        try environment.run(
            environment.cli, "vm", "click", name, String(pears.x + 20), String(pears.y + pears.height / 2))
        #expect(
            try await environment.eventually(timeout: .seconds(5)) {
                try element("Pears", in: try environment.elements(of: name)).states.contains(.checked)
            }, "a click on Pears' box checks it")
        let colours = try #require(try element("Red", in: try environment.elements(of: name)).box, "the combo box")
        try environment.run(
            environment.cli, "vm", "click", name, String(colours.x + colours.width / 2),
            String(colours.y + colours.height / 2))
        try await Task.sleep(for: .seconds(1))
        let others = ["Green", "Blue"]
        let items = try environment.elements(of: name, ["--scope", "screen"]).tree.elements.filter {
            others.contains($0.name) && $0.box != nil
        }
        let lines = try environment.screenLines(of: name).filter { others.contains(Self.words(of: $0)) }
        let placed = lines.filter { line in items.contains { Self.centred($0.box!, line) } }
        let listed = items.map { "\($0.name) \($0.box!)" }
        #expect(
            lines.count == 2 && placed.count == 2,
            "the open list: \(listed), lines \(lines.map { "\($0.text) \($0.x),\($0.y)" })")
        try environment.run(environment.cli, "vm", "key", name, "esc")
        try await open("Fruit Two")
        try check("two windows")
        _ = try guest(name, "pkill -u \(Self.account) -f '[g]tk3-window.py Fruit One'", in: environment)
        try await Task.sleep(for: .seconds(2))
        try check("moved into the first one's place")
        try environment.run(environment.cli, "vm", "resize", name, "2560x1600")
        try await Task.sleep(for: .seconds(3))
        try check("after a resize")
        try environment.run(environment.cli, "vm", "resize", name, "2880x1800")

        _ = try environment.detach(
            name, ["zenity", "--list", "--checklist", "--column", "Pick", "--column", "Name", "FALSE", "one"],
            options: ["--desktop"])
        defer { _ = try? guest(name, Self.pkill("zenity"), in: environment) }
        let zenity = try #require(
            try await waitForWindow(of: "zenity", on: name, in: environment, timeout: .seconds(20)), "zenity")
        #expect(zenity.tree.elements.allSatisfy { $0.box == nil }, "GTK 4 gives no box")
    }

    // MARK: - Wayland

    // The file manager and settings app read at the screenshot's size, and their named elements lie inside their OCR
    // lines where their toolkit gives boxes: KDE's Qt apps do, GNOME's GTK 4 apps don't, and Firefox on GNOME does
    // through OSMates' Shell extension. Qt's elements have names. What an invoke does is recorded.
    func checkTheWaylandTree(_ row: WaylandRow, of name: String, in environment: IntegrationEnvironment)
        async throws
    {
        let apps = row == .gnome ? ["nautilus", "gnome-control-center", "firefox"] : ["dolphin", "systemsettings"]
        for app in apps {
            _ = try environment.detach(name, [app], options: ["--desktop"])
            defer { _ = try? guest(name, Self.pkill(app), in: environment) }
            let read = try await waitForWindow(of: app, on: name, in: environment, timeout: .seconds(40))
            guard let read else {
                Issue.record("\(row.rawValue): \(app)'s tree")
                continue
            }
            print(read.summary("Desktop accessibility \(row.rawValue) \(app)"))
            if ["nautilus", "gnome-control-center"].contains(app) {
                #expect(read.tree.elements.allSatisfy { $0.box == nil }, "\(app): GTK 4 gives no box")
            } else {
                let (compared, outside) = try namesInsideTheirBoxes(of: name, in: environment)
                #expect(compared > 0 && outside.isEmpty, "\(app): \(compared) compared, outside \(outside)")
            }
            let shot = try screenshot(of: name, in: environment)
            #expect(
                read.tree.displayWidth == shot.width && read.tree.displayHeight == shot.height,
                "\(app): \(read.tree.displayWidth)x\(read.tree.displayHeight), shown \(shot.width)x\(shot.height)")
            let named = read.tree.elements.filter { !$0.name.isEmpty }.count
            #expect(named * 2 >= read.tree.elements.count, "\(app): \(named) of \(read.tree.elements.count) named")
            if let item = read.tree.elements.first(where: {
                [.listitem, .treeitem].contains($0.role) && $0.actions.contains(.invoke)
            }) {
                let invoked = try? environment.act(name, item.ref, "invoke")
                print("Desktop accessibility \(row.rawValue) \(app) invoke \(item.name): \(invoked ?? "failed")")
            }
        }
    }
}
