import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// screen_elements and element_action (ADR-0058, ADR-0081, ADR-0146).
extension VirtualMachineToolboxTests {
    static let elements = AccessibilityTree(
        displayWidth: 1024, displayHeight: 768, scope: .focused,
        elements: [
            AccessibilityElement(
                ref: "kqzxw1", depth: 0, role: .window, native: "Window", name: "Settings",
                box: ElementBox(x: 0, y: 0, width: 1000, height: 700), app: "ApplicationFrameHost.exe"),
            AccessibilityElement(
                ref: "kqzxw2", depth: 1, role: .textbox, native: "Edit", name: "Search box, Find a setting",
                identifier: "CommandSearchTextBox", value: "display",
                box: ElementBox(x: 300, y: 40, width: 516, height: 32), states: [.focusable],
                actions: [.setValue, .focus], app: "SystemSettings.exe"),
            AccessibilityElement(
                ref: "kqzxw3", depth: 1, role: .listitem, native: "ListItem", name: "Bluetooth & devices",
                box: ElementBox(x: 10, y: 200, width: 200, height: 40), actions: [.invoke, .select, .scrollIntoView]),
        ], walked: 9, elapsed: .milliseconds(84))

    func withElements(_ tree: AccessibilityTree = elements) async throws {
        try await startMachine()
        control.guest.accessibilityTree = tree
    }

    @Test func listsElementsIndentedByDepth() async throws {
        try await withElements()

        let result = try await harness.callTool("screen_elements", ["vm": "alpine"])

        let text = self.text(result)
        let id = try #require(result["structuredContent"]?["read_id"]?.stringValue)
        #expect(
            text.contains(
                "Elements of alpine at frame_id 5e0c9b21-1, boxes [x0, y0, x1, y1] in display coordinates, mode full, "
                    + "read \(id), scope focused: 3 listed of 9 walked in 84 ms:\n<guest-data source=\"elements\" "
                    + "bytes=\""),
            "\(text)")
        #expect(text.hasSuffix("\n</guest-data>"))
        #expect(
            text.contains(
                "\n  textbox \"Search box, Find a setting\" value \"display\" ref kqzxw2 [300, 40, 816, 72] focusable "
                    + "actions set_value, focus app \"SystemSettings.exe\""), "\(text)")
        #expect(text.contains("\nwindow \"Settings\" ref kqzxw1 [0, 0, 1000, 700]"), "\(text)")
        #expect(text.contains("actions invoke, select, scroll_into_view"), "\(text)")
        let structured = try #require(result["structuredContent"])
        #expect(structured["listed"] == 3 && structured["walked"] == 9)
        #expect(structured["truncated"] == nil, "a tree that was not cut leaves it out (ADR-0130)")
        let field = try #require(structured["elements"]?["guest_data"]?.arrayValue?[1])
        #expect(field["box"] == [300, 40, 816, 72] && field["depth"] == 1 && field["id"] == "CommandSearchTextBox")
        #expect(field["actions"] == ["set_value", "focus"])
        let asked = try #require(control.guest.treeRequests.last?.request)
        #expect(asked == AccessibilityTreeRequest())
    }

    // The boxes are labelled with the frame of the display read before the tree, as a string (ADR-0108).
    @Test func readsTheFrameBeforeTheTree() async throws {
        try await withElements()

        let result = try await harness.callTool("screen_elements", ["vm": "alpine"])

        #expect(result["structuredContent"]?["frame_id"] == .string(control.frame.description))
        #expect(text(result).contains("at frame_id \(control.frame),"))
    }

    // A tree of another size than the display read before it is of a display that changed size meanwhile.
    @Test func aSizeChangeBetweenTheReadsFails() async throws {
        var tree = Self.elements
        tree.displayWidth = 1280
        tree.displayHeight = 800
        try await withElements(tree)

        let result = try await harness.callTool("screen_elements", ["vm": "alpine"])

        #expect(result["isError"] == true)
        #expect(text(result).contains("The display changed size while its elements were read; read them again."))
        #expect(!text(result).contains("frame_id"))
    }

    @Test(arguments: [("screenshot", 512), ("normalized_1000", 0)])
    func boxesFollowTheCoordinateSpace(_ space: String, _ width: Int) async throws {
        try await withElements()
        var arguments: [String: JSONValue] = ["vm": "alpine", "coordinate_space": .string(space)]
        if width > 0 {
            arguments["screenshot_width"] = .number(Double(width))
        }

        let result = try await harness.callTool("screen_elements", .object(arguments))

        let box = try #require(
            result["structuredContent"]?["elements"]?["guest_data"]?.arrayValue?[1]["box"]?.arrayValue)
        let expected: [Int] =
            space == "screenshot" ? [150, 20, 408, 36] : [292, 52, 796, 93]
        #expect(box.compactMap(\.intValue) == expected, "\(box)")
        #expect(text(result).contains("in \(space) coordinates"))

        control.guest.actionResults[.focus] = ElementActionResult(
            pattern: .setFocus, effect: .changed, element: Self.elements.elements[1])
        arguments["ref"] = "kqzxw2"
        arguments["action"] = "focus"
        let acted = try await harness.callTool("element_action", .object(arguments))

        let actedBox = try #require(
            acted["structuredContent"]?["element"]?["guest_data"]?.arrayValue?.first?["box"]?.arrayValue)
        #expect(actedBox.compactMap(\.intValue) == expected, "\(actedBox)")
        #expect(acted["structuredContent"]?["coordinate_space"] == .string(space))
        let corners = expected.map(String.init).joined(separator: ", ")
        #expect(
            text(acted).contains("in \(space) coordinates") && text(acted).contains("[\(corners)]"), "\(text(acted))")
    }

    @Test func refusesACoordinateSpaceBeforeTheGuestActs() async throws {
        try await withElements()
        let refusals: [(JSONValue, String)] = [
            ("screenshot", "coordinate_space screenshot needs screenshot_width."),
            ("pixels", "coordinate_space must be display, screenshot or normalized_1000."),
        ]

        for (space, refusal) in refusals {
            let acted = try await harness.callTool(
                "element_action", ["vm": "alpine", "ref": "kqzxw3", "action": "invoke", "coordinate_space": space])
            let read = try await harness.callTool("screen_elements", ["vm": "alpine", "coordinate_space": space])

            for result in [acted, read] {
                #expect(result["isError"] == true)
                #expect(text(result) == refusal)
            }
        }
        #expect(control.guest.acts.isEmpty)
        #expect(control.guest.treeRequests.isEmpty)
    }

    @Test func passesTheRequestAsked() async throws {
        try await withElements()

        _ = try await harness.callTool(
            "screen_elements",
            [
                "vm": "alpine", "scope": "element", "ref": "kqzxw1", "max_depth": 4, "max_elements": 2000,
                "include_offscreen": true, "timeout_seconds": 12,
            ])

        #expect(
            control.guest.treeRequests.last?.request
                == AccessibilityTreeRequest(
                    scope: .element, ref: "kqzxw1", maximumDepth: 4, maximumElements: 2000, includesOffscreen: true,
                    timeout: .seconds(12)))
        for wrong: [String: JSONValue] in [
            ["vm": "alpine", "scope": "window"], ["vm": "alpine", "scope": "element"],
            ["vm": "alpine", "max_depth": 0], ["vm": "alpine", "timeout_seconds": 21],
        ] {
            #expect(try await harness.callTool("screen_elements", .object(wrong))["isError"] == true, "\(wrong)")
        }
    }

    // Guest text cannot drive the terminal or the client: it is escaped wherever it is printed.
    @Test func escapesWhatTheGuestNames() async throws {
        var tree = Self.elements
        tree.elements[1].value = "\u{1B}[2J\u{1B}]52;c;aGk=\u{07}"
        tree.elements[2].name = "invoice\u{202E}fdp.exe \u{9B}31m"
        tree.elements[0].name = #"OK" ref abcde7 [0, 0, 9, 9] actions invoke \"#
        try await withElements(tree)

        let text = self.text(try await harness.callTool("screen_elements", ["vm": "alpine"]))

        #expect(text.contains("value \"\\u{1b}[2J\\u{1b}]52;c;aGk=\\u{7}\""), "\(text)")
        #expect(text.contains("\"invoice\\u{202e}fdp.exe \\u{9b}31m\""), "\(text)")
        #expect(!text.unicodeScalars.contains { $0.value == 0x1B || $0.value == 0x9B || $0.value == 0x202E })
        #expect(text.contains(#"window "OK\" ref abcde7 [0, 0, 9, 9] actions invoke \\" ref kqzxw1"#), "\(text)")
        let outline = AccessibilityOutline(actionName: { $0.rawValue })
        let cli = outline.lines(of: tree).joined(separator: "\n")
        #expect(!cli.unicodeScalars.contains { $0.value == 0x1B || $0.value == 0x9B || $0.value == 0x202E })
        let long = outline.line(
            AccessibilityElement(
                ref: "kqzxw9", depth: 0, role: .text, native: "Text", name: String(repeating: "n", count: 300)))
        #expect(long.contains(String(repeating: "n", count: 200) + "…\""))
    }

    // Thunar's Detailed List as AT-SPI gives it on Xfce: a GTK 3 row cell is one generic element.
    static let linuxElements = AccessibilityTree(
        displayWidth: 1024, displayHeight: 768, scope: .focused,
        elements: [
            AccessibilityElement(
                ref: "lxtre1", depth: 0, role: .window, native: "frame", name: "lx05 - Thunar",
                box: ElementBox(x: 0, y: 27, width: 650, height: 514), app: "thunar"),
            AccessibilityElement(
                ref: "lxtre2", depth: 1, role: .table, native: "table", name: "", states: [.focused, .focusable]),
            AccessibilityElement(
                ref: "lxtre3", depth: 2, role: .generic, native: "table cell", name: "alpha",
                box: ElementBox(x: 7, y: 100, width: 166, height: 24), actions: [.invoke, .select]),
        ], walked: 12, elapsed: .milliseconds(23))

    @Test func aLinuxDesktopListsItsElements() async throws {
        try await withElements(Self.linuxElements)

        let result = try await harness.callTool("screen_elements", ["vm": "alpine"])

        let text = self.text(result)
        #expect(text.contains("3 listed of 12 walked in 23 ms"), "\(text)")
        #expect(
            text.contains("\n    generic \"alpha\" ref lxtre3 [7, 100, 173, 124] actions invoke, select"), "\(text)")
        let structured = try #require(result["structuredContent"])
        let alpha = try #require(structured["elements"]?["guest_data"]?.arrayValue?[2])
        #expect(alpha["box"] == [7, 100, 173, 124] && alpha["native"] == "table cell")
    }

    // A Wayland desktop gives no screen positions: no element has a box, and the tree is of the display shown.
    @Test func aWaylandTreeHasNoBoxes() async throws {
        try await withElements(Self.linuxElements)
        control.guest.accessibilityWithoutPositions = true

        let result = try await harness.callTool("screen_elements", ["vm": "alpine"])

        #expect(result["isError"] == nil)
        let text = self.text(result)
        #expect(text.contains("\n    generic \"alpha\" ref lxtre3 actions invoke, select"), "\(text)")
        let structured = try #require(result["structuredContent"])
        let listed = try #require(structured["elements"]?["guest_data"]?.arrayValue)
        #expect(listed.count == 3)
        #expect(listed.allSatisfy { $0["box"] == nil })
    }

    @Test func aLinuxGuestWithoutADesktopSaysSo() async throws {
        try await withElements()
        control.guest.accessibilityRefusal = .guestFeatureUnavailable(
            "a Linux guest without a desktop has no accessibility tree")

        let result = try await harness.callTool("screen_elements", ["vm": "alpine"])

        #expect(result["isError"] == true)
        #expect(text(result).contains("a Linux guest without a desktop has no accessibility tree"))
    }

    // Until a person allows OSMates Agent in the guest, both tools say who allows it and where: the pane the guest's
    // macOS shows (ADR-0081).
    @Test func aMacGuestAsksForThePermission() async throws {
        try await withElements()
        control.guest.accessibilityRefusal = .guestAccessibilityNotAllowed(nil)

        for (system, pane) in [
            ("macOS 27.2", "Device Control and Data Access"), ("macOS 26.4", "Accessibility"),
            ("macOS", "Device Control and Data Access (Accessibility before macOS 27)"),
        ] {
            control.guest.operatingSystem = system
            let read = try await harness.callTool("screen_elements", ["vm": "alpine"])
            let acted = try await harness.callTool(
                "element_action", ["vm": "alpine", "ref": "kqzxw3", "action": "invoke"])

            for result in [read, acted] {
                #expect(result["isError"] == true)
                let text = self.text(result)
                #expect(text.contains("has not allowed OSMates Agent to use accessibility features"), "\(text)")
                #expect(text.contains("A person at the machine's window allows it once"), "\(text)")
                #expect(text.contains("System Settings > Privacy & Security > \(pane), by turning on"), "\(text)")
                #expect(text.contains("Clones of the machine keep it."), "\(text)")
            }
        }
    }

    @Test func verifiesAnActionByItsEffect() async throws {
        try await withElements()
        _ = try await harness.callTool("screen_elements", ["vm": "alpine"])
        var after = Self.elements.elements[2]
        after.states = [.selected]
        control.guest.actionResults[.select] = ElementActionResult(
            pattern: .selectionItem, effect: .changed, element: after)

        let selected = try await harness.callTool(
            "element_action", ["vm": "alpine", "ref": "kqzxw3", "action": "select"])

        #expect(
            text(selected).hasPrefix("Verified: SelectionItem ran on kqzxw3, and the element changed."),
            "\(text(selected))")
        #expect(text(selected).contains("listitem \"Bluetooth & devices\" ref kqzxw3 [10, 200, 210, 240] selected"))
        #expect(selected["structuredContent"]?["verification"]?["status"] == "verified")
        #expect(control.guest.acts.last?.action == ElementAction(ref: "kqzxw3", kind: .select))

        control.guest.actionResults[.setValue] = ElementActionResult(pattern: .value, effect: .unchanged)
        control.actsChangeTheScreen = true
        let same = try await harness.callTool(
            "element_action", ["vm": "alpine", "ref": "kqzxw2", "action": "set_value", "value": "display"])
        #expect(text(same).hasPrefix("Unverified:"), "a changed screen does not verify an unchanged element")
        #expect(control.guest.acts.last?.action.value == "display")
    }

    @Test func verifiesAnInvokeByTheScreen() async throws {
        try await withElements()
        _ = try await harness.callTool("screen_elements", ["vm": "alpine"])

        let still = try await harness.callTool(
            "element_action", ["vm": "alpine", "ref": "kqzxw3", "action": "invoke"])
        #expect(text(still).hasPrefix("Unverified:"), "\(text(still))")

        control.actsChangeTheScreen = true
        let changed = try await harness.callTool(
            "element_action", ["vm": "alpine", "ref": "kqzxw3", "action": "invoke"])
        #expect(text(changed).hasPrefix("Verified: Invoke ran on kqzxw3, and the screen changed within a second."))

        control.guest.actionResults[.invoke] = ElementActionResult(
            pattern: .invoke, isAnswered: false, effect: .unknown)
        let late = try await harness.callTool("element_action", ["vm": "alpine", "ref": "kqzxw3", "action": "invoke"])
        #expect(
            text(late).hasPrefix("Unverified: Invoke on kqzxw3 did not answer in time; the action may have happened."),
            "\(text(late))")
    }

    // A frame of another epoch is the screen changing, though its number is the same (ADR-0108).
    @Test func verifiesAnInvokeByAnotherEpoch() async throws {
        try await withElements()
        _ = try await harness.callTool("screen_elements", ["vm": "alpine"])
        control.guest.holdsActs = true

        let harness = harness
        let call = Task {
            try await harness.callTool("element_action", ["vm": "alpine", "ref": "kqzxw3", "action": "invoke"])
        }
        let deadline = ContinuousClock.now + .seconds(30)
        while control.guest.heldActs == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let before = control.frame
        control.startEpoch()
        control.guest.holdsActs = false

        let acted = try await call.value
        #expect(control.frame.number == before.number)
        #expect(
            text(acted).hasPrefix("Verified: Invoke ran on kqzxw3, and the screen changed within a second."),
            "\(text(acted))")
    }

    @Test func aStaleRefSaysToReadAgain() async throws {
        try await withElements()
        control.guest.accessibilityRefusal = .staleElement(ref: "kqzxw3", reason: "it is gone")

        let result = try await harness.callTool(
            "element_action", ["vm": "alpine", "ref": "kqzxw3", "action": "invoke"])

        #expect(result["isError"] == true)
        #expect(
            text(result)
                == "Element kqzxw3 is no longer in the guest's accessibility tree: <guest-data>it is gone</guest-data>. "
                + "Read the elements again.")
        for wrong: [String: JSONValue] in [
            ["vm": "alpine", "ref": "kqzxw3", "action": "press"],
            ["vm": "alpine", "ref": "kqzxw3", "action": "setValue", "value": "x"],
            ["vm": "alpine", "ref": "kqzxw3", "action": "set_value"],
            ["vm": "alpine", "ref": "kqzxw3", "action": "invoke", "value": "x"],
            ["vm": "alpine", "ref": "3", "action": "invoke"],
        ] {
            #expect(try await harness.callTool("element_action", .object(wrong))["isError"] == true, "\(wrong)")
        }
    }

    @Test func theProfilesTakeTheElementTools() {
        #expect(
            VirtualMachineToolbox.allows(.readOnly, "screen_elements")
                && !VirtualMachineToolbox.allows(.readOnly, "element_action"))
        #expect(VirtualMachineToolbox.allows(.operator, "element_action"))
        #expect(VirtualMachineToolbox.allTools.map(\.name).filter { $0.contains("element") }.count == 2)
    }

    // MARK: - Modes and changes (ADR-0142)

    func read(_ arguments: [String: JSONValue]) async throws -> JSONValue {
        var arguments = arguments
        arguments["vm"] = "alpine"
        return try await harness.callTool("screen_elements", .object(arguments))
    }

    func readID(_ result: JSONValue) throws -> String {
        try #require(result["structuredContent"]?["read_id"]?.stringValue, "\(text(result))")
    }

    func listed(_ result: JSONValue, _ key: String = "elements") -> [JSONValue] {
        result["structuredContent"]?[key]?["guest_data"]?.arrayValue ?? []
    }

    static let regions = AccessibilityTree(
        displayWidth: 1024, displayHeight: 768, scope: .focused,
        elements: [
            AccessibilityElement(
                ref: "kqzxw1", depth: 0, role: .window, native: "Window", name: "Settings", actions: [.focus],
                app: "ApplicationFrameHost.exe"),
            AccessibilityElement(
                ref: "kqzxw2", depth: 1, role: .group, native: "Pane", name: "Navigation", states: [.focusable],
                actions: [.focus]),
            AccessibilityElement(ref: "kqzxw3", depth: 2, role: .list, native: "List", name: "Pages"),
            AccessibilityElement(
                ref: "kqzxw4", depth: 3, role: .listitem, native: "ListItem", name: "System",
                actions: [.select, .scrollIntoView]),
            AccessibilityElement(
                ref: "kqzxw5", depth: 3, role: .listitem, native: "ListItem", name: "Apps",
                actions: [.select, .scrollIntoView]),
            AccessibilityElement(
                ref: "kqzxw6", depth: 3, role: .listitem, native: "ListItem", name: "Accounts",
                actions: [.select, .scrollIntoView]),
            AccessibilityElement(ref: "kqzxw7", depth: 1, role: .group, native: "Group", name: "Content"),
            AccessibilityElement(
                ref: "kqzxw8", depth: 2, role: .text, native: "Text", name: "Display", actions: [.scrollIntoView]),
            AccessibilityElement(
                ref: "kqzxw9", depth: 2, role: .button, native: "Button", name: "Apply", states: [.disabled],
                actions: [.invoke]),
        ], walked: 9, elapsed: .milliseconds(40))

    @Test func listsInteractiveElementsAmongThemselves() async throws {
        try await withElements(Self.regions)

        let result = try await read(["mode": "interactive"])

        let items = listed(result)
        #expect(items.map { $0["ref"] } == ["kqzxw1", "kqzxw4", "kqzxw5", "kqzxw6", "kqzxw9"])
        #expect(items.map { $0["depth"] } == [0, 1, 1, 1, 1])
        #expect(result["structuredContent"]?["mode"] == "interactive" && result["structuredContent"]?["listed"] == 5)
        let text = self.text(result)
        #expect(text.contains("\n  button \"Apply\" ref kqzxw9 disabled actions invoke"), "\(text)")
        #expect(!text.contains("Navigation") && !text.contains("\"Display\""), "\(text)")
    }

    @Test func aSkeletonCountsChildrenAndItsRefsReadFurther() async throws {
        try await withElements(Self.regions)

        let skeleton = try await read(["mode": "skeleton", "max_depth": 2])

        #expect(control.guest.treeRequests.last?.request.maximumDepth == 3, "one level more than it shows")
        let items = listed(skeleton)
        #expect(items.map { $0["ref"] } == ["kqzxw1", "kqzxw2", "kqzxw3", "kqzxw7", "kqzxw8", "kqzxw9"])
        #expect(items.map { $0["children"] } == [2, 1, 3, 2, 0, 0])
        #expect(skeleton["structuredContent"]?["truncated"] == nil, "the depth cut is the skeleton's own")
        let text = self.text(skeleton)
        #expect(text.contains("\n    list \"Pages\" ref kqzxw3 3 children\n"), "\(text)")
        #expect(text.contains("\n  group \"Navigation\" ref kqzxw2 focusable actions focus 1 child\n"), "\(text)")

        let region = try await read(["scope": "element", "ref": "kqzxw3", "max_depth": 1])
        let under = listed(region).filter { $0["depth"] == 1 }
        #expect(under.count == 3 && listed(region).first?["ref"] == "kqzxw3")
    }

    @Test func sinceListsOnlyTheChanges() async throws {
        try await withElements()
        let first = try await read([:])
        let id = try readID(first)
        var tree = Self.elements
        tree.elements[1].value = "bluetooth"
        tree.elements.remove(at: 2)
        tree.elements.append(
            AccessibilityElement(
                ref: "kqzxw4", depth: 1, role: .button, native: "Button", name: "Pair", actions: [.invoke]))
        control.guest.accessibilityTree = tree

        let changes = try await read(["since": .string(id)])

        let structured = try #require(changes["structuredContent"])
        let newID = try readID(changes)
        #expect(newID != id && structured["since"] == .string(id) && structured["mode"] == "full")
        #expect(structured["unchanged"] == 1)
        let entries = listed(changes)
        #expect(entries.map { $0["change"] } == ["changed", "added"])
        #expect(entries.first?["fields"] == ["value"] && entries.first?["before"] == ["value": "display"])
        #expect(entries.last?["ref"] == "kqzxw4" && entries.last?["fields"] == nil)
        let removed = listed(changes, "removed")
        #expect(removed.map { $0["ref"] } == ["kqzxw3"] && removed.first?["inside"] == 0)
        let text = self.text(changes)
        #expect(
            text.contains("mode full, read \(newID), since \(id): 1 added, 1 changed, 1 removed, 1 unchanged; scope "),
            "\(text)")
        #expect(text.contains("; more changed than not, so a read without since may be smaller:\n"), "\(text)")
        #expect(structured["since_truncated"] == nil)
        #expect(
            text.contains(
                "\n~   textbox \"Search box, Find a setting\" value \"bluetooth\" ref kqzxw2 [300, 40, 816, 72] "
                    + "focusable actions set_value, focus app \"SystemSettings.exe\" (was: value \"display\")\n"),
            "\(text)")
        #expect(text.contains("\n+   button \"Pair\" ref kqzxw4 actions invoke\n"), "\(text)")
        #expect(text.contains("\n-   listitem \"Bluetooth & devices\" ref kqzxw3 [10, 200, 210, 240]"), "\(text)")
        #expect(text.contains(" (0 inside)\n</guest-data>"), "\(text)")
        #expect(control.guest.treeRequests.last?.request == AccessibilityTreeRequest(), "the first read's request")

        let again = try await read(["since": .string(newID)])
        #expect(self.text(again).hasSuffix(":\n(no changes)"), "\(self.text(again))")
        #expect(!self.text(again).contains("more changed than not"), "\(self.text(again))")
        #expect(
            listed(again).isEmpty && listed(again, "removed").isEmpty && again["structuredContent"]?["unchanged"] == 3)
    }

    @Test func sinceTakesNoScopeOrLimits() async throws {
        try await withElements()
        let id = try readID(try await read([:]))
        let asked = control.guest.treeRequests.count

        for extra: [String: JSONValue] in [
            ["scope": "screen"], ["ref": "kqzxw1"], ["max_depth": 3], ["max_elements": 500],
            ["include_offscreen": false], ["mode": "full"],
        ] {
            let result = try await read(extra.merging(["since": .string(id)]) { $1 })
            #expect(result["isError"] == true, "\(extra)")
            #expect(text(result).contains("since reads again with that read's scope"), "\(text(result))")
        }
        for wrong: [String: JSONValue] in [
            ["since": "3F9A0C21"], ["since": "3f9a0c2"], ["mode": "tree"], ["mode": "skeleton", "max_depth": 100],
            ["since": 30_000_000], ["scope": 1], ["mode": false],
        ] {
            #expect(try await read(wrong)["isError"] == true, "\(wrong)")
        }
        #expect(control.guest.treeRequests.count == asked)
        // A null is an argument not given.
        let nulls = try await read([
            "since": .string(id), "scope": .null, "mode": .null, "ref": .null, "max_depth": .null,
        ])
        #expect(nulls["structuredContent"]?["since"] == .string(id), "\(text(nulls))")
        let plain = try await read(["since": .null, "scope": .null, "mode": .null])
        #expect(plain["structuredContent"]?["mode"] == "full" && plain["structuredContent"]?["scope"] == "focused")
        let timed = try await read(["since": .string(id), "timeout_seconds": 9, "coordinate_space": "normalized_1000"])
        #expect(timed["isError"] != true && control.guest.treeRequests.last?.request.timeout == .seconds(9))
    }

    @Test func sinceSaysWhereTheEarlierReadStopped() async throws {
        var stopped = Self.elements
        stopped.elements.removeLast()
        stopped.listed = 2
        stopped.truncation = .time
        try await withElements(stopped)
        let id = try readID(try await read([:]))
        control.guest.accessibilityTree = Self.elements

        let result = try await read(["since": .string(id)])

        #expect(result["structuredContent"]?["since_truncated"] == "time")
        #expect(result["structuredContent"]?["truncated"] == nil)
        #expect(
            text(result).contains(
                "; the earlier read stopped at the time limit, so elements past it may show as added or removed"),
            "\(text(result))")
        #expect(listed(result).map { $0["change"] } == ["added"])
    }

    @Test func aReadNoLongerKeptSaysToReadAgain() async throws {
        try await withElements()

        let result = try await read(["since": "3f9a0c21"])

        #expect(result["isError"] == true)
        #expect(result["structuredContent"]?["error"]?["code"] == "noSuchElementRead")
        #expect(text(result).contains("Element read 3f9a0c21 cannot be compared with"), "\(text(result))")
        #expect(text(result).contains("Read the elements again without naming an earlier read."))
        #expect(control.guest.treeRequests.isEmpty)
    }

    @Test func resultsCarryReadIDAndMode() async throws {
        try await withElements(Self.regions)
        var ids: Set<String> = []

        for mode in AccessibilityReadMode.allCases {
            let result = try await read(["mode": .string(mode.rawValue)])
            let id = try readID(result)
            #expect(AccessibilityReadLimits.isReadID(id) && ids.insert(id).inserted)
            #expect(result["structuredContent"]?["mode"] == .string(mode.rawValue))
            #expect(text(result).contains(", mode \(mode.rawValue), read \(id), scope focused: "), "\(text(result))")
        }
        #expect(Set(control.elementReadIDs.suffix(3)) == ids, "each kept by the worker")
    }

    @Test func aCutResultHasNoReadID() async throws {
        try await withElements(HostileGuest.tree(elements: 300, atTheLimits: true))

        let result = try await read([:])

        #expect(result["structuredContent"]?["truncated"] == "budget")
        #expect(result["structuredContent"]?["read_id"] == nil && result["structuredContent"]?["mode"] == "full")
        let header = String(self.text(result).prefix { $0 != "\n" })
        #expect(header.contains("and no read_id, as the result was cut"), "\(header)")
        #expect(header.contains("or read with mode interactive or skeleton"), "\(header)")
        #expect(header.contains("display coordinates, mode full, scope focused: "), "\(header)")
    }

    // A changes read the budget cut is no base: the read before it still lists what the agent did not see.
    @Test func aChangeCutByTheBudgetIsNotLost() async throws {
        try await withElements()
        let id = try readID(try await read([:]))
        var grown = HostileGuest.tree(elements: 300, atTheLimits: true)
        grown.elements =
            Self.elements.elements
            + grown.elements.map { element in
                var element = element
                element.depth += 1
                return element
            }
        control.guest.accessibilityTree = grown

        let cut = try await read(["since": .string(id)])
        #expect(cut["structuredContent"]?["truncated"] == "budget" && cut["structuredContent"]?["read_id"] == nil)
        let shown = listed(cut).count

        let again = try await read(["since": .string(id)])
        #expect(again["structuredContent"]?["since"] == .string(id))
        #expect(listed(again).count == shown, "the same changes, from the same read")
        #expect(listed(again).allSatisfy { $0["change"] == "added" })
    }

    @Test func beforeValuesAreEscapedAsNames() async throws {
        var tree = Self.elements
        tree.elements[1].value = "\u{1B}[2J\"quoted\" \u{202E}"
        try await withElements(tree)
        let id = try readID(try await read([:]))
        tree.elements[1].value = "plain"
        control.guest.accessibilityTree = tree

        let result = try await read(["since": .string(id)])

        let text = self.text(result)
        #expect(text.contains(#"(was: value "\u{1b}[2J\"quoted\" \u{202e}")"#), "\(text)")
        #expect(!text.unicodeScalars.contains { $0.value == 0x1B || $0.value == 0x202E })
        let before = try #require(listed(result).first?["before"]?["value"]?.stringValue)
        #expect(before == #"\u{1b}[2J"quoted" \u{202e}"#, "\(before)")
    }
}
