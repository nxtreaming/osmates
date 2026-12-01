import Foundation
import OSMatesDomain
import OSMatesImages
import Testing

// A macOS guest's controls through AX, once a person allows OSMates Agent, which the test does as a person
// through the guest's own pointer and keyboard (ADR-0081).
extension IntegrationTests.MacOS {
    // macOS 27 asks '"OSMates Agent" would like to control this Mac and access your data.' under the title Device
    // Control and Data Access; earlier ones '... would like to control this computer using accessibility features.'
    static func showsAccessibilityRequest(_ lines: [ScreenText]) -> Bool {
        lines.contains { $0.text.contains("OSMates Agent") }
            && lines.contains { $0.text.contains("would like to control this") }
    }

    func elementsOnMacOS(_ screen: MacScreen) async throws {
        let session = try MCPSession(environment: screen.environment, machine: screen.machine)
        defer { session.close() }
        do {
            // Hidden, Terminal stays out of the way of the windows the step opens, and of their keys.
            try await screen.key("cmd+h", to: "Terminal")
            try await allowsOSMatesAgent(screen)
            try await readsFinder(screen)
            try await readsLean(screen, session)
            try await actsOnSystemSettings(screen, session)
            try await closesFinderAndItsRefGoesStale(screen)
        } catch {
            _ = try? screen.environment.osmatesSSH(screen.machine, "rm -rf ~/Tree")
            try? await bringsTerminalBack(screen)
            throw error
        }
        _ = try screen.environment.osmatesSSH(screen.machine, "rm -rf ~/Tree")
        try await bringsTerminalBack(screen)
    }

    // The first read asks macOS, which shows its request; the read itself says who allows it and where, in the pane of
    // the guest's version (ADR-0081).
    private func allowsOSMatesAgent(_ screen: MacScreen) async throws {
        let environment = screen.environment
        let name = screen.machine
        let pane = try #require(
            try environment.info(of: name).agent?.guest.flatMap(MacAccessibilityPane.init(guest:)),
            "the guest's macOS version")
        var before = ""
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                before = try environment.run(environment.cli, "vm", "info", name)
                return before.contains(
                    "Accessibility: not allowed yet; a person allows OSMates Agent in the machine's "
                        + "\(pane.path).")
            }, "\(before)")
        let refused = environment.failure(["vm", "elements", name])
        #expect(
            refused?.contains("has not allowed OSMates Agent to use accessibility features") == true,
            "\(refused ?? "it read")")
        #expect(refused?.contains("\(pane.path), by turning on OSMates Agent") == true, "\(refused ?? "")")
        // System Settings is not open yet, so the pane's title also tells the request.
        #expect(
            try await screen.shows(timeout: .seconds(10)) { lines in
                Self.showsAccessibilityRequest(lines)
                    || lines.contains { $0.text.contains("OSMates Agent") }
                        && lines.contains { $0.text == pane.rawValue }
            }, "macOS's request: \(screen.textOrError())")
        print("macOS's request: \(screen.textOrError())")

        try screen.click(text: "Open System Settings")
        #expect(
            try await screen.shows(timeout: .seconds(30)) { lines in
                lines.contains { $0.text == "OSMates Agent" } && lines.contains { $0.text == pane.rawValue }
            }, "the \(pane.rawValue) list: \(screen.textOrError())")
        try screen.clickSwitch(inRowOf: "OSMates Agent")
        try await screen.authenticates(password: Self.password)
        let allowed = try await environment.eventually(timeout: .seconds(30)) {
            try environment.run(environment.cli, "vm", "info", name).contains("Accessibility: allowed.")
        }
        #expect(allowed, "vm info: \((try? environment.run(environment.cli, "vm", "info", name)) ?? "")")
        _ = try environment.osmatesSSH(name, "pkill -x 'System Settings'")
    }

    private static let files = ["tree alpha.txt", "tree beta.txt"]

    // An OCR line with the text that starts inside the box, at its height: Finder's list may read its columns as one.
    private func shows(_ text: String, inside box: ElementBox, of name: String, _ environment: IntegrationEnvironment)
        throws -> Bool
    {
        try environment.screenLines(of: name).contains { line in
            let middle = line.y + line.height / 2
            return line.text.contains(text) && (box.x - 4...box.x + box.width).contains(line.x)
                && (box.y...box.y + box.height).contains(middle)
        }
    }

    private func readsFinder(_ screen: MacScreen) async throws {
        let environment = screen.environment
        let name = screen.machine
        _ = try environment.osmatesSSH(
            name, "mkdir -p ~/Tree && : > ~/Tree/'tree alpha.txt' && : > ~/Tree/'tree beta.txt' && open ~/Tree")
        try await screen.clickTitle("Tree")
        try await screen.key("cmd+2", to: "Finder")
        var read = try environment.elements(of: name)
        var listed: [String: AccessibilityElement] = [:]
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                read = try environment.elements(of: name)
                guard let finder = read.tree.window(of: "Finder"), finder.first?.name == "Tree" else {
                    return false
                }
                listed = [:]
                for file in Self.files {
                    listed[file] = finder.first { ($0.name == file || $0.value == file) && $0.box != nil }
                }
                return listed.count == Self.files.count
            }, "Finder's Tree and its files: \(read.tree.elements.prefix(40))")
        print(read.summary("Finder's tree"))
        #expect(read.tree.displayWidth == 2880 && read.tree.displayHeight == 1800, "boxes in the screenshot's pixels")
        #expect(read.tree.truncation == nil, "\(read.tree.truncation?.rawValue ?? "")")
        for (file, element) in listed {
            let box = try #require(element.box)
            #expect(
                try await environment.eventually(timeout: .seconds(10)) {
                    try shows(String(file.prefix(10)), inside: box, of: name, environment)
                }, "OCR of \(file) inside \(box): \(screen.textOrError())")
        }
    }

    // The sidebar's row selects its pane; the search field takes a value that the next read gives back.
    private func actsOnSystemSettings(_ screen: MacScreen, _ session: MCPSession) async throws {
        let environment = screen.environment
        let name = screen.machine
        _ = try environment.osmatesSSH(name, "open -b com.apple.systempreferences")
        func settings(_ tree: AccessibilityTree) -> ArraySlice<AccessibilityElement>? {
            tree.window(of: "System Settings")
        }
        var read = try environment.elements(of: name)
        var row: AccessibilityElement?
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                read = try environment.elements(of: name)
                row = settings(read.tree)?.first {
                    ($0.role == .treeitem || $0.role == .row) && $0.name == "Appearance"
                }
                return row != nil
            }, "System Settings' sidebar: \(read.tree.elements.prefix(40))")
        print(read.summary("System Settings' tree"))
        #expect(read.tree.elapsed.duration < AccessibilityLimits.defaultTimeout && read.tree.truncation != .time)
        let appearance = try #require(row)
        print("The sidebar's row: \(appearance.role) \(appearance.native) \(appearance.actions)")
        let invoked = try environment.act(name, appearance.ref, "invoke")
        #expect(invoked.hasPrefix("Verified"), "\(invoked)")
        // System Settings' window has no title on macOS 27.2, so the row's selection tells the pane.
        #expect(
            try await environment.eventually(timeout: .seconds(10)) {
                settings(try environment.elements(of: name).tree)?.contains {
                    ($0.role == .treeitem || $0.role == .row) && $0.name == "Appearance"
                        && $0.states.contains(.selected)
                } == true
            }, "Appearance is not selected")

        read = try environment.elements(of: name)
        let search = try #require(
            settings(read.tree)?.first { $0.role == .textbox && $0.native.hasSuffix("AXSearchField") },
            "the search field: \(read.tree.elements.prefix(40))")
        let set = try environment.act(name, search.ref, "set-value", "Displays")
        #expect(set.hasPrefix("Verified"), "\(set)")
        let searched = try #require(
            settings(try environment.elements(of: name).tree)?.first { $0.native == search.native })
        #expect(searched.value == "Displays", "\(searched.value ?? "no value")")

        // The same through MCP: screen_elements lists System Settings, and Finder's Tree folder behind it with its
        // files and the boxes the CLI gives; element_action sets the search field. A listing stops at a result's 32 KiB
        // of the guest's text, so Finder's window is read by its ref, as the cut listing says to (ADR-0102).
        func listed(_ arguments: [String: Any]) throws -> [[String: Any]] {
            let listing = try session.call("screen_elements", arguments.merging(["vm": name]) { $1 })
            #expect(listing["isError"] as? Bool != true, "\(MCPSession.text(of: listing))")
            return ((listing["structuredContent"] as? [String: Any])?["elements"] as? [String: Any])?["guestData"]
                as? [[String: Any]] ?? []
        }
        func isRoot(_ element: [String: Any], of app: String) -> Bool {
            element["depth"] as? Int == 0 && element["app"] as? String == app
        }
        let structured = try listed(["scope": "screen", "max_elements": 2000])
        #expect(structured.contains { isRoot($0, of: "System Settings") }, "\(structured.prefix(3))")
        let windows = try listed(["scope": "screen", "max_depth": 1])
        let finderRef = try #require(
            windows.first { isRoot($0, of: "Finder") && $0["name"] as? String == "Tree" }?["ref"] as? String,
            "Finder's Tree through MCP: \(windows.filter { $0["depth"] as? Int == 0 })")
        let finder = try listed(["scope": "element", "ref": finderRef, "max_elements": 2000])
        for file in Self.files {
            #expect(
                finder.contains {
                    ($0["name"] as? String == file || $0["value"] as? String == file) && $0["box"] != nil
                },
                "\(file) through MCP")
        }
        let cliRoot = try #require(
            try environment.elements(of: name, ["--scope", "screen", "--elements", "2000"]).tree
                .window(of: "Finder")?.first)
        let cliBox = try #require(cliRoot.box)
        #expect(
            finder.first?["box"] as? [Int]
                == [cliBox.x, cliBox.y, cliBox.x + cliBox.width, cliBox.y + cliBox.height],
            "Finder's window box through MCP and the CLI")
        let field = try #require(
            structured.first { ($0["native"] as? String)?.hasSuffix("AXSearchField") == true }?["ref"] as? String,
            "the search field through MCP")
        let typed = try session.call(
            "element_action", ["vm": name, "ref": field, "action": "set_value", "value": "Sharing"])
        #expect(MCPSession.text(of: typed).hasPrefix("Verified"), "\(MCPSession.text(of: typed))")
        #expect(
            settings(try environment.elements(of: name).tree)?.first { $0.native == search.native }?.value
                == "Sharing")
        _ = try environment.osmatesSSH(name, "pkill -x 'System Settings'")
    }

    // Notes with one note and System Settings at General, in each mode and as changes (ADR-0142).
    private func readsLean(_ screen: MacScreen, _ session: MCPSession) async throws {
        let environment = screen.environment
        let name = screen.machine
        let lean = LeanElementReads(environment: environment, machine: name, session: session)
        func notes(_ tree: AccessibilityTree) -> ArraySlice<AccessibilityElement>? {
            tree.window(of: "Notes")
        }
        func body(_ tree: AccessibilityTree) -> AccessibilityElement? {
            notes(tree)?.first { $0.native.hasSuffix("AXTextArea") && $0.actions.contains(.setValue) }
        }
        _ = try environment.osmatesSSH(name, "open -a Notes")
        defer { _ = try? environment.osmatesSSH(name, "pkill -x Notes") }
        var read = try environment.elements(of: name)
        #expect(
            try await environment.eventually(timeout: .seconds(45)) {
                read = try environment.elements(of: name)
                return notes(read.tree) != nil
            }, "Notes' window: \(read.tree.elements.prefix(10))")
        // The first run's sheet, then a note of its own.
        if let next = notes(read.tree)?.first(where: { $0.role == .button && $0.name == "Continue" }) {
            _ = try environment.act(name, next.ref, "invoke")
        }
        if body(try environment.elements(of: name).tree) == nil {
            let tree = try environment.elements(of: name).tree
            if let new = notes(tree)?.first(where: {
                $0.role == .button && $0.actions.contains(.invoke)
                    && ($0.name.localizedCaseInsensitiveContains("new note")
                        || $0.name.localizedCaseInsensitiveContains("compose"))
            }) {
                _ = try environment.act(name, new.ref, "invoke")
            } else {
                try await screen.key("cmd+n", to: "Notes")
            }
        }
        #expect(
            try await environment.eventually(timeout: .seconds(20)) {
                read = try environment.elements(of: name)
                return body(read.tree) != nil
            }, "Notes' text area: \(read.tree.elements.prefix(30))")
        let text = try #require(body(read.tree), "Notes' text area")
        _ = try environment.act(name, text.ref, "set-value", "Elements")
        try await lean.check("notes") { tree in
            let text = try #require(body(tree), "Notes' text area")
            let set = try environment.act(name, text.ref, "set-value", "Elements lean")
            #expect(set.hasPrefix("Verified"), "\(set)")
            // A window named by its note goes and comes back with another name.
            return { changes in changes.entries.contains { $0.element.native.hasSuffix("AXTextArea") } }
        }
        _ = try? environment.osmatesSSH(name, "pkill -x Notes")

        func settings(_ tree: AccessibilityTree) -> ArraySlice<AccessibilityElement>? {
            tree.window(of: "System Settings")
        }
        func general(_ tree: AccessibilityTree) -> AccessibilityElement? {
            settings(tree)?.first {
                ($0.role == .treeitem || $0.role == .row) && $0.name == "General" && $0.actions.contains(.invoke)
            }
        }
        func field(_ tree: AccessibilityTree) -> AccessibilityElement? {
            settings(tree)?.first { $0.role == .textbox && $0.native.hasSuffix("AXSearchField") }
        }
        _ = try environment.osmatesSSH(name, "open -b com.apple.systempreferences")
        defer { _ = try? environment.osmatesSSH(name, "pkill -x 'System Settings'") }
        #expect(
            try await environment.eventually(timeout: .seconds(45)) {
                read = try environment.elements(of: name)
                return general(read.tree) != nil
            }, "System Settings' General: \(read.tree.elements.prefix(40))")
        let row = try #require(general(read.tree), "the General row")
        let invoked = try environment.act(name, row.ref, "invoke")
        #expect(invoked.hasPrefix("Verified"), "\(invoked)")
        #expect(
            try await environment.eventually(timeout: .seconds(10)) {
                general(try environment.elements(of: name).tree)?.states.contains(.selected) == true
            }, "General is not selected")
        try await lean.check("system-settings") { tree in
            let search = try #require(field(tree), "the search field")
            let set = try environment.act(name, search.ref, "set-value", "Displays")
            #expect(set.hasPrefix("Verified"), "\(set)")
            return { changes in
                changes.entries.contains { $0.element.native == search.native && $0.fields.contains(.value) }
            }
        }
        _ = try? environment.osmatesSSH(name, "pkill -x 'System Settings'")
    }

    // Finder's close button closes its window, whose ref then names nothing.
    private func closesFinderAndItsRefGoesStale(_ screen: MacScreen) async throws {
        let environment = screen.environment
        let name = screen.machine
        _ = try environment.osmatesSSH(name, "open ~/Tree")
        var finder: ArraySlice<AccessibilityElement>?
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                finder = try environment.elements(of: name).tree.window(of: "Finder")
                return finder?.first?.name == "Tree"
            }, "Finder's Tree")
        let root = try #require(finder?.first)
        let close = try #require(
            finder?.first { $0.native == "AXButton:AXCloseButton" }, "the close button: \(Array(finder ?? []))")
        let closed = try environment.act(name, close.ref, "invoke")
        #expect(closed.hasPrefix("Verified"), "\(closed)")
        var stale: String?
        #expect(
            try await environment.eventually(timeout: .seconds(10)) {
                stale = environment.failure(["vm", "act", name, root.ref, "focus"])
                return stale?.contains("is no longer in the guest's accessibility tree") == true
            }, "\(stale ?? "it acted")")
    }

    // ADR-0040 and ADR-0081: the variant's package, signed as the app's agent, keeps the grant; an ad hoc one asks
    // again. The host then puts its own package back, which keeps it too.
    func updatesKeepingTheGrant(_ screen: MacScreen, variants: URL) async throws {
        let environment = screen.environment
        let name = screen.machine
        let variant = variants.appending(path: "osmates-agent-macos-arm64")
        let package = variants.appending(path: "osmates-agent-macos-arm64.pkg")
        let old = try environment.variant(variant, for: .macOS)
        let new = try environment.appAgent(for: .macOS)
        let requirement = try IntegrationEnvironment.run(
            URL(filePath: "/usr/bin/codesign"), ["-d", "-r-", variant.path])
        let adHoc = requirement.contains("cdhash")
        let short = String(
            try IntegrationEnvironment.run(URL(filePath: "/usr/bin/shasum"), ["-a", "256", variant.path]).prefix(8))
        let agent = "/Library/Application Support/OSMates/OSMates Agent.app/Contents/MacOS/osmates-agent"
        let installs = "grep -c 'Executing script \"postinstall\" in .*com.osmates.agent' /var/log/install.log || true"
        let before = try environment.guestOutput(name, "/bin/sh", "-c", installs)
        let mark = try environment.lastEvent(of: name)
        try environment.run(environment.cli, "vm", "copy", package.path, "\(name):/private/tmp/agent-variant.pkg")
        // The package's postinstall restarts the agent, which drops this request.
        _ = try? environment.exec(
            name, ["/usr/sbin/installer", "-pkg", "/private/tmp/agent-variant.pkg", "-target", "/"])
        let installed = ContinuousClock.now
        #expect(
            try await environment.eventually(timeout: .seconds(300)) {
                try environment.showsUpdate(of: name, from: old, to: new, after: mark)
            }, "\((try? environment.events(of: name)) ?? [])")
        print("A macOS agent was updated in \(ContinuousClock.now - installed).")
        let digest = try environment.guestOutput(name, "shasum", "-a", "256", agent)
        #expect(digest.hasPrefix(try environment.guestAgent(for: .macOS).agentSHA256.hex))
        let after = try environment.guestOutput(name, "/bin/sh", "-c", installs)
        #expect((Int(after) ?? 0) > (Int(before) ?? 0) + 1, "postinstall ran \(before), then \(after) times")
        #expect(try !environment.screenText(of: name).contains("Background Items Added"))

        let hellos = try environment.guestOutput(
            name, "/bin/sh", "-c", "grep 'The session helper of' /var/log/osmates-agent.log || true")
        print("The session helpers' hellos:\n\(hellos)")
        let expected = "build \(short), accessibility \(adHoc ? "not allowed" : "allowed")"
        #expect(hellos.contains(expected), "\(adHoc ? "ad hoc" : "signed"): \(expected)")

        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                try environment.run(environment.cli, "vm", "info", name).contains("Accessibility: allowed.")
            }, "the reinstalled package")
        let read = try environment.elements(of: name)
        #expect(read.tree.window(of: "Terminal") != nil, "\(read.tree.elements.prefix(10))")
    }

    // A clone carries the grant on its disk, under a new machine identifier: no request shows (ADR-0081). It keeps the
    // source's hardware model, which RestoreImages reads as one this Mac runs, and says that iCloud may ask again;
    // identity checks show which values the clone preserves (ADR-0132).
    func cloneIsAllowed(of name: String, identity: MacIdentity) async throws {
        let environment = try #require(self.environment)
        let clone = "\(name)-clone"
        let cloned = try environment.run(environment.cli, "vm", "clone", name, clone)
        defer { environment.remove(clone) }
        #expect(cloned.contains("iCloud in \(clone) may ask for your Apple Account again."), "\(cloned)")
        let library = IntegrationTests.CloudImages.library
        let source = MachineBundle(library: library, id: try #require(try environment.info(of: name).configuration?.id))
        let copy = MachineBundle(library: library, id: try #require(try environment.info(of: clone).configuration?.id))
        #expect(try Data(contentsOf: copy.hardwareModel) == Data(contentsOf: source.hardwareModel))
        // A start passes on no answer too, so osmatesd's answer for a model this Mac made is checked here.
        let images = RestoreImages(executable: environment.app.appending(path: "Contents/Helpers/osmatesd"))
        #expect(await images.runs(hardwareModelAt: source.hardwareModel) == true, "the source's model runs here")
        #expect(await images.runs(hardwareModelAt: copy.hardwareModel) == true, "the clone's model runs here")
        try environment.run(environment.cli, "vm", "start", clone, "--wait", "agent")
        #expect(
            try Data(contentsOf: copy.machineIdentifier) != Data(contentsOf: source.machineIdentifier),
            "a clone's first boot makes its own identifier")
        let cloneIdentity = try MacIdentity.read(clone, in: environment)
        print("macOS: \(clone)'s \(cloneIdentity); against \(name), \(identity.kept(by: cloneIdentity)).")
        #expect(cloneIdentity.model == identity.model)
        #expect(cloneIdentity.provisioningUDID != identity.provisioningUDID, "a new identifier, a new UDID")
        let started = ContinuousClock.now
        let allowed = try await environment.eventually(timeout: .seconds(120)) {
            try environment.run(environment.cli, "vm", "info", clone).contains("Accessibility: allowed.")
        }
        #expect(allowed, "\((try? environment.run(environment.cli, "vm", "info", clone)) ?? "")")
        print("The clone was allowed \(ContinuousClock.now - started) after its agent answered.")
        var read = try environment.elements(of: clone, ["--scope", "screen"])
        #expect(
            try await environment.eventually(timeout: .seconds(60)) {
                read = try environment.elements(of: clone, ["--scope", "screen"])
                return read.tree.elements.contains { $0.depth == 0 && ($0.role == .window || $0.role == .menubar) }
            }, "\(read.tree.elements.prefix(10))")
        print(read.summary("The clone's screen"))
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            let lines = try environment.screenLines(of: clone)
            #expect(!Self.showsAccessibilityRequest(lines), "the clone asked: \(lines.map(\.text))")
            try await Task.sleep(for: .seconds(2))
        }
        try await environment.stopsAndWaits(clone)
    }
}
