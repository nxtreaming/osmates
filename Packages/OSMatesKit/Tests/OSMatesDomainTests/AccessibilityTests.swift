import Foundation
import OSMatesDomain
import Testing

// What the host asks of a guest's accessibility tree and takes from it (ADR-0058, ADR-0081).
@Suite struct AccessibilityTests {
    static func element(
        _ ref: String = "kqzxw1", depth: Int = 0, name: String = "OK", box: ElementBox? = nil,
        app: String? = nil
    ) -> AccessibilityElement {
        AccessibilityElement(
            ref: ref, depth: depth, role: .button, native: "Button", name: name, box: box,
            states: [.focusable], actions: [.invoke, .focus], app: app)
    }

    static func tree(_ elements: [AccessibilityElement], walked: Int? = nil) -> AccessibilityTree {
        AccessibilityTree(
            displayWidth: 2880, displayHeight: 1800, scope: .focused, elements: elements,
            walked: walked ?? elements.count, elapsed: .milliseconds(80))
    }

    @Test func requestsKeepToTheirBounds() throws {
        try AccessibilityTreeRequest().validate()
        try AccessibilityTreeRequest(scope: .element, ref: "kqzxw41").validate()
        try AccessibilityTreeRequest(maximumDepth: 100, maximumElements: 2000, timeout: .seconds(20)).validate()
        for wrong in [
            AccessibilityTreeRequest(maximumDepth: 0), AccessibilityTreeRequest(maximumDepth: 101),
            AccessibilityTreeRequest(maximumElements: 0), AccessibilityTreeRequest(maximumElements: 2001),
            AccessibilityTreeRequest(timeout: .milliseconds(499)), AccessibilityTreeRequest(timeout: .seconds(21)),
            AccessibilityTreeRequest(scope: .element), AccessibilityTreeRequest(scope: .screen, ref: "kqzxw41"),
            AccessibilityTreeRequest(scope: .element, ref: "Kqzxw41"),
        ] {
            #expect(throws: AccessibilityError.self, "\(wrong)") { try wrong.validate() }
        }
    }

    @Test func actionsTakeAValueOnlyToSetIt() throws {
        try ElementAction(ref: "kqzxw41", kind: .setValue, value: "Xin chào").validate()
        try ElementAction(ref: "kqzxw41", kind: .scrollIntoView).validate()
        for wrong in [
            ElementAction(ref: "kqzxw41", kind: .setValue),
            ElementAction(ref: "kqzxw41", kind: .invoke, value: "x"),
            ElementAction(
                ref: "kqzxw41", kind: .setValue, value: String(repeating: "ạ", count: 100_000)),
            ElementAction(ref: "kqzx41", kind: .invoke), ElementAction(ref: "kqzxw", kind: .invoke),
            ElementAction(ref: "kqzxw12345678901", kind: .invoke),
            ElementAction(ref: "kqzxw41", kind: .invoke, timeout: .seconds(30)),
        ] {
            #expect(throws: AccessibilityError.self, "\(wrong)") { try wrong.validate() }
        }
    }

    @Test func aTreeIsOneFlatArrayInPreorder() throws {
        let good = Self.tree([
            Self.element("kqzxw1"), Self.element("kqzxw2", depth: 1), Self.element("kqzxw3", depth: 2),
            Self.element("kqzxw4", depth: 1), Self.element("kqzxw5", depth: 0),
        ])
        try good.validate(against: AccessibilityTreeRequest())

        let jump = Self.tree([Self.element("kqzxw1"), Self.element("kqzxw2", depth: 2)])
        let first = Self.tree([Self.element("kqzxw1", depth: 1)])
        let deep = Self.tree([
            Self.element("kqzxw1"), Self.element("kqzxw2", depth: 1), Self.element("kqzxw3", depth: 2),
        ])
        let twice = Self.tree([Self.element("kqzxw1"), Self.element("kqzxw1", depth: 1)])
        let tags = Self.tree([Self.element("kqzxw1"), Self.element("abcde2", depth: 1)])
        for (tree, request) in [
            (jump, AccessibilityTreeRequest()), (first, AccessibilityTreeRequest()),
            (deep, AccessibilityTreeRequest(maximumDepth: 1)), (twice, AccessibilityTreeRequest()),
            (tags, AccessibilityTreeRequest()),
        ] {
            #expect(throws: AccessibilityError.self) { try tree.validate(against: request) }
        }
        try deep.validate(against: AccessibilityTreeRequest(maximumDepth: 1).with(depth: 2))
    }

    @Test func refusesWhatBreaksTheLimits() throws {
        let many = (1...2001).map { Self.element("kqzxw\($0)") }
        let checks: [(AccessibilityTree, String)] = [
            (Self.tree(many), "2001 elements"),
            (Self.tree([Self.element()], walked: 2001), "walked past the limit"),
            (
                Self.tree([Self.element(box: ElementBox(x: 2800, y: 0, width: 100, height: 10))]),
                "a box off the display"
            ),
            (Self.tree([Self.element(box: ElementBox(x: 0, y: 0, width: 0, height: 10))]), "an empty box"),
            (Self.tree([Self.element(box: ElementBox(x: .max, y: 0, width: 1, height: 1))]), "a box at Int.max"),
            (Self.tree([Self.element(box: ElementBox(x: 1, y: 0, width: .max, height: 1))]), "a box of Int.max"),
            (Self.tree([Self.element(box: ElementBox(x: 0, y: .max, width: 1, height: .max))]), "a box past Int.max"),
            (Self.tree([Self.element(name: String(repeating: "n", count: 2049))]), "a name of 2049 bytes"),
            (Self.tree([Self.element(name: "a\u{9B}b")]), "C1 in a name"),
            (Self.tree([Self.element(name: "a\u{7F}b")]), "DEL in a name"),
            (Self.tree([Self.element(app: String(repeating: "a", count: 1025))]), "an app of 1025 bytes"),
            (Self.tree([Self.element(app: "a\nb.exe")]), "a newline in an app"),
        ]
        for (tree, reason) in checks {
            #expect(throws: AccessibilityError.self, "\(reason)") {
                try tree.validate(against: AccessibilityTreeRequest(maximumElements: 2000))
            }
        }
        var long = Self.element()
        long.identifier = String(repeating: "i", count: 1025)
        var native = Self.element()
        native.native = String(repeating: "N", count: 257)
        var value = Self.element()
        value.value = String(repeating: "v", count: 4097)
        var display = Self.tree([Self.element()])
        display.displayWidth = 100_000
        var late = Self.tree([Self.element()])
        late.elapsed = .milliseconds(9000)
        var scope = Self.tree([Self.element()])
        scope.scope = .element
        var cut = Self.tree([Self.element()], walked: 10)
        cut.truncation = .elements
        for tree in [Self.tree([long]), Self.tree([native]), Self.tree([value]), display, late, scope, cut] {
            #expect(throws: AccessibilityError.self) { try tree.validate(against: AccessibilityTreeRequest()) }
        }
        var screen = Self.tree([Self.element()])
        screen.scope = .screen
        try screen.validate(against: AccessibilityTreeRequest())
        var vietnamese = Self.element(name: "Xin chào", box: ElementBox(x: 0, y: 0, width: 2880, height: 1800))
        vietnamese.value = "dòng một\ndòng hai\t\u{1B}[2J"
        try Self.tree([vietnamese]).validate(against: AccessibilityTreeRequest())
    }

    @Test func anActionsResultFitsTheAction() throws {
        let invoke = ElementAction(ref: "kqzxw1", kind: .invoke)
        for pattern in [ElementPattern.invoke, .toggle, .selectionItem, .expandCollapse] {
            try ElementActionResult(pattern: pattern, effect: .unknown).validate(against: invoke)
        }
        try ElementActionResult(pattern: .rangeValue, effect: .changed, element: Self.element())
            .validate(against: ElementAction(ref: "kqzxw1", kind: .setValue, value: "4"))
        for (result, action) in [
            (ElementActionResult(pattern: .value, effect: .changed), invoke),
            (ElementActionResult(pattern: .invoke, effect: .gone, element: Self.element()), invoke),
            (ElementActionResult(pattern: .invoke, isAnswered: false, effect: .changed), invoke),
            (ElementActionResult(pattern: .invoke, effect: .changed, element: Self.element(depth: 1)), invoke),
            (ElementActionResult(pattern: .toggle, effect: .changed), ElementAction(ref: "kqzxw1", kind: .focus)),
        ] {
            #expect(throws: AccessibilityError.self, "\(result)") { try result.validate(against: action) }
        }
    }

    @Test func roundTripsAsJSON() throws {
        var element = Self.element(box: ElementBox(x: 1, y: 2, width: 3, height: 4), app: "Notepad.exe")
        element.value = "hello"
        element.isValueCut = true
        let tree = Self.tree([element])
        let decoded = try JSONDecoder().decode(AccessibilityTree.self, from: JSONEncoder().encode(tree))
        #expect(decoded == tree)
        let request = GuestRequest.accessibilityTree(
            .tree(AccessibilityTreeRequest(scope: .screen, maximumElements: 2000), mode: .interactive))
        #expect(try JSONDecoder().decode(GuestRequest.self, from: JSONEncoder().encode(request)) == request)
        let changes = GuestRequest.accessibilityTree(.changes(since: "3f9a0c21", timeout: .seconds(5)))
        #expect(try JSONDecoder().decode(GuestRequest.self, from: JSONEncoder().encode(changes)) == changes)
        let action = GuestRequest.elementAction(ElementAction(ref: "kqzxw1", kind: .setValue, value: "x"))
        #expect(try JSONDecoder().decode(GuestRequest.self, from: JSONEncoder().encode(action)) == action)
        let reply = GuestReply.elementAction(ElementActionResult(pattern: .value, effect: .changed, element: element))
        #expect(try JSONDecoder().decode(GuestReply.self, from: JSONEncoder().encode(reply)) == reply)
    }

    // Neither waits for a process, so a paused machine refuses both; the supervisor checks both before they go.
    @Test func guestRequestsCheckBoth() throws {
        #expect(!GuestRequest.accessibilityTree(.tree(AccessibilityTreeRequest(), mode: .full)).continuesAProcess)
        #expect(!GuestRequest.elementAction(ElementAction(ref: "kqzxw1", kind: .invoke)).continuesAProcess)
        #expect(throws: AccessibilityError.self) {
            try GuestRequest.accessibilityTree(.tree(AccessibilityTreeRequest(maximumDepth: 0), mode: .full)).validate()
        }
        #expect(throws: AccessibilityError.self) {
            try GuestRequest.accessibilityTree(.changes(since: "nothex00", timeout: .seconds(5))).validate()
        }
        #expect(throws: AccessibilityError.self) {
            try GuestRequest.elementAction(ElementAction(ref: "x", kind: .invoke)).validate()
        }
    }

    // AX gives headings and switches, which UI Automation's table never does (ADR-0081).
    @Test func rolesIncludeHeadingAndSwitch() throws {
        #expect(AccessibilityRole(rawValue: "heading") == .heading)
        #expect(AccessibilityRole(rawValue: "switch") == .switch)
        var element = Self.element()
        element.role = .switch
        element.native = "AXCheckBox:AXSwitch"
        element.states = [.checked, .focusable]
        let decoded = try JSONDecoder().decode(
            AccessibilityTree.self, from: JSONEncoder().encode(Self.tree([element])))
        #expect(decoded.elements.first?.role == .switch)
        #expect(String(decoding: try JSONEncoder().encode(AccessibilityRole.heading), as: UTF8.self) == "\"heading\"")
    }

    @Test func boxesHaveCenters() {
        let box = ElementBox(x: 598, y: 81, width: 1032, height: 64)
        #expect(box.center == DisplayPoint(x: 1114, y: 113))
    }

    // A tree read back from a recording, which another process may have written (ADR-0107 point 12).
    @Test func aTreeReadBackKeepsTheShapeOfACapture() throws {
        try Self.tree([Self.element(depth: 0), Self.element(depth: 1), Self.element(depth: 0)]).validateOutline()
        try Self.tree([]).validateOutline()
        #expect(throws: AccessibilityError.self) {
            try Self.tree([Self.element(depth: 0), Self.element(depth: 2)]).validateOutline()
        }
        #expect(throws: AccessibilityError.self) { try Self.tree([Self.element(depth: 1)]).validateOutline() }
        #expect(throws: AccessibilityError.self) {
            try Self.tree((0...101).map { Self.element(depth: $0) }).validateOutline()
        }
        #expect(throws: AccessibilityError.self) {
            try Self.tree(Array(repeating: Self.element(), count: 2001)).validateOutline()
        }
    }

    @Test func escapesEveryStringOfATree() {
        var element = Self.element(name: "Notes \u{202E}txt.exe", app: "App\u{1B}]52;c;x\u{7}")
        element.native = "AX\u{7}"
        element.identifier = "id\u{200F}"
        element.value = "line\n"
        let escaped = Self.tree([element]).escaped().elements[0]
        let fields: [String?] = [
            escaped.name, escaped.native, escaped.identifier, escaped.value, escaped.app, escaped.ref,
        ]
        #expect(
            fields.compactMap(\.self).allSatisfy { field in
                !field.unicodeScalars.contains {
                    $0.properties.isBidiControl || $0.properties.generalCategory == .control
                }
            })
        #expect(escaped.name == "Notes \\u{202e}txt.exe")
    }
}

extension AccessibilityTreeRequest {
    fileprivate func with(depth: Int) -> AccessibilityTreeRequest {
        var request = self
        request.maximumDepth = depth
        return request
    }
}
