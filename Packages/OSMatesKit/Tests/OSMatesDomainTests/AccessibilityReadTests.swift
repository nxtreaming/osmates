import Foundation
import OSMatesDomain
import Testing

// Interactive reads, skeletons and the changes since a read, on hand-made trees (ADR-0142).
@Suite struct AccessibilityReadTests {
    static func element(
        _ ref: String, _ depth: Int, _ role: AccessibilityRole = .button, _ name: String = "",
        native: String? = nil, value: String? = nil, box: ElementBox? = nil, states: [AccessibilityState] = [],
        actions: [ElementActionKind] = [], app: String? = nil, cut: Bool = false
    ) -> AccessibilityElement {
        AccessibilityElement(
            ref: ref, depth: depth, role: role, native: native ?? role.rawValue.capitalized, name: name, value: value,
            box: box, states: states, actions: actions, app: app, isCut: cut)
    }

    static func tree(_ elements: [AccessibilityElement], truncation: AccessibilityTruncation? = nil)
        -> AccessibilityTree
    {
        AccessibilityTree(
            displayWidth: 2880, displayHeight: 1800, scope: .focused, elements: elements, walked: elements.count,
            truncation: truncation, elapsed: .milliseconds(80))
    }

    // Each ref renewed, as every listing gives new ones.
    static func renewed(_ tree: AccessibilityTree, tag: String = "nnnnn") -> AccessibilityTree {
        var tree = tree
        for index in tree.elements.indices {
            tree.elements[index].ref = tag + String(tree.elements[index].ref.drop { $0.isLetter })
        }
        return tree
    }

    static let settings = tree([
        element("aaaaa1", 0, .window, "Settings", actions: [.focus], app: "ApplicationFrameHost.exe"),
        element("aaaaa2", 1, .group, "Navigation", states: [.focusable], actions: [.focus]),
        element("aaaaa3", 2, .listitem, "System", actions: [.invoke, .select, .scrollIntoView]),
        element("aaaaa4", 2, .listitem, "Bluetooth & devices", actions: [.select, .scrollIntoView]),
        element("aaaaa5", 1, .group, "Content"),
        element("aaaaa6", 2, .text, "Display", actions: [.scrollIntoView]),
        element("aaaaa7", 2, .textbox, "Search box", value: "", states: [.focused], actions: [.setValue, .focus]),
        element("aaaaa8", 2, .button, "Apply", states: [.disabled], actions: [.invoke]),
    ])

    @Test func interactiveKeepsRootsFocusAndOperatingActions() throws {
        let denied = Self.element("aaaaa9", 0, .window, "Administrator: Command Prompt", states: [.denied], cut: true)
        var tree = Self.settings
        tree.elements += [
            Self.element("aaaaa10", 2, .checkbox, "Night light", actions: [.toggle]),
            Self.element("aaaaa11", 2, .treeitem, "Display", actions: [.expand, .collapse]),
            denied,
        ]

        let read = tree.interactive()

        #expect(
            read.elements.map(\.ref) == [
                "aaaaa1", "aaaaa3", "aaaaa4", "aaaaa7", "aaaaa8", "aaaaa10", "aaaaa11", "aaaaa9",
            ],
            "a pane that takes only the focus and a text that only scrolls are left out")
        #expect(read.elements.map(\.depth) == [0, 1, 1, 1, 1, 1, 1, 0], "depths among the kept")
        #expect(read.elements[4].states == [.disabled], "a disabled button stays, marked")
        #expect(read.listed == 8 && read.walked == tree.walked)
        #expect(ElementActionKind.operating == [.invoke, .toggle, .expand, .collapse, .select, .setValue])
        try read.validateOutline()
    }

    @Test func aSkeletonCountsListedChildren() throws {
        // Read at depth 3 to show 2: the counts at depth 2 come from the hidden level.
        let deep = Self.tree(
            [
                Self.element("aaaaa1", 0, .window, "Settings", app: "ApplicationFrameHost.exe"),
                Self.element("aaaaa2", 1, .group, "Navigation"),
                Self.element("aaaaa3", 2, .list, "Pages"),
                Self.element("aaaaa4", 3, .listitem, "System", cut: true),
                Self.element("aaaaa5", 3, .listitem, "Apps"),
                Self.element("aaaaa6", 1, .group, "Content"),
                Self.element("aaaaa7", 2, .text, "Display"),
                Self.element("aaaaa8", 0, .window, "Hung", states: [.unresponsive], cut: true),
            ], truncation: .depth)

        let skeleton = deep.skeleton(depth: 2)

        #expect(skeleton.elements.map(\.ref) == ["aaaaa1", "aaaaa2", "aaaaa3", "aaaaa6", "aaaaa7", "aaaaa8"])
        #expect(skeleton.elements.map(\.children) == [2, 1, 2, 1, 0, nil], "an unresponsive window has no count")
        #expect(skeleton.truncation == nil, "the depth cut is the skeleton's own")
        #expect(skeleton.elements.filter(\.isCut).map(\.ref) == ["aaaaa8"])
        try skeleton.validateOutline()

        // A walk that stopped at the element limit leaves the elements it was in cut, with their counts so far.
        var stopped = deep
        stopped.elements = Array(deep.elements.prefix(5))
        stopped.truncation = .elements
        let partial = stopped.skeleton(depth: 2)
        #expect(partial.truncation == .elements)
        #expect(partial.elements.map(\.children) == [1, 1, 2])
        #expect(partial.elements.map(\.isCut) == [true, true, true])

        // One that stopped on a shown element's first child: none listed yet, so far.
        stopped.elements = Array(deep.elements.prefix(3))
        let early = stopped.skeleton(depth: 2)
        #expect(early.elements.map(\.children) == [1, 1, 0])
        #expect(early.elements.map(\.isCut) == [true, true, true], "Pages is not a leaf")
    }

    @Test func anUnchangedTreeHasNoChanges() {
        let now = Self.renewed(Self.settings)

        let comparison = now.compared(with: Self.settings, since: "3f9a0c21")

        #expect(comparison.changes.entries.isEmpty && comparison.changes.removed.isEmpty)
        #expect(comparison.changes.unchanged == 8)
        #expect(comparison.held.map(\.ref) == Self.settings.elements.map(\.ref), "the refs the reader holds")
        #expect(comparison.earlierRefs["aaaaa3"] == "nnnnn3")
    }

    @Test func addedSubtreesAreWholeAndRemovedOnesAreTheirTops() {
        var now = Self.renewed(Self.settings)
        let dialog = [
            Self.element("nnnnn20", 1, .dialog, "Rename"),
            Self.element("nnnnn21", 2, .textbox, "New name", actions: [.setValue]),
            Self.element("nnnnn22", 2, .button, "OK", actions: [.invoke]),
        ]
        now.elements.insert(contentsOf: dialog, at: 4)
        now.elements.removeSubrange(1...3)

        let changes = now.compared(with: Self.settings, since: "3f9a0c21").changes

        #expect(changes.entries.map(\.element.ref) == ["nnnnn20", "nnnnn21", "nnnnn22"])
        #expect(changes.entries.allSatisfy { $0.change == .added && $0.fields.isEmpty && $0.before == nil })
        #expect(changes.entries.map(\.element.depth) == [1, 2, 2])
        #expect(changes.removed.map(\.element.ref) == ["aaaaa2"], "the top of the subtree, by the ref held")
        #expect(changes.removed.first?.inside == 2)
        #expect(changes.unchanged == 5 && changes.added == 3 && changes.changed == 0)
    }

    @Test func changedFieldsCarryTheirValuesBefore() {
        var now = Self.renewed(Self.settings)
        now.elements[6].value = "display"
        now.elements[6].states = []
        now.elements[1].box = ElementBox(x: 0, y: 0, width: 300, height: 900)

        let changes = now.compared(with: Self.settings, since: "3f9a0c21").changes

        #expect(changes.entries.map(\.element.ref) == ["nnnnn2", "nnnnn7"], "in preorder, with their new refs")
        let navigation = changes.entries[0]
        #expect(navigation.change == .changed && navigation.fields == [.box])
        #expect(navigation.before?.box == nil, "a box absent before is named and left out")
        let search = changes.entries[1]
        #expect(search.fields == [.value, .states])
        #expect(search.before?.value == "" && search.before?.states == [.focused])
        #expect(search.before?.box == nil && search.before?.actions == nil, "only the fields that differ")
        #expect(changes.unchanged == 6)
    }

    @Test func aRenamedElementIsRemovedAndAdded() {
        var now = Self.renewed(Self.settings)
        now.elements[5].name = "Display settings"

        let changes = now.compared(with: Self.settings, since: "3f9a0c21").changes

        #expect(changes.entries.map(\.element.ref) == ["nnnnn6"] && changes.entries.first?.change == .added)
        #expect(changes.removed.map(\.element.ref) == ["aaaaa6"])
    }

    @Test func windowsThatSwapOrderAreUnchanged() {
        let notepad = [
            Self.element("aaaaa10", 0, .window, "Untitled - Notepad", app: "Notepad.exe"),
            Self.element("aaaaa11", 1, .document, "Text editor", actions: [.setValue]),
        ]
        var before = Self.settings
        before.elements += notepad
        var now = Self.renewed(Self.tree(notepad + Self.settings.elements))
        now.elements[0].states = []

        let changes = now.compared(with: before, since: "3f9a0c21").changes

        #expect(changes.entries.isEmpty && changes.removed.isEmpty && changes.unchanged == 10)
    }

    @Test func theKthOfAKeyPairsWithTheKth() {
        let rows = Self.tree([
            Self.element("aaaaa1", 0, .window, "Folder", app: "explorer.exe"),
            Self.element("aaaaa2", 1, .listitem, "file", value: "1"),
            Self.element("aaaaa3", 1, .listitem, "file", value: "2"),
            Self.element("aaaaa4", 1, .listitem, "file", value: "3"),
        ])
        var now = Self.renewed(rows)
        now.elements.remove(at: 3)

        let changes = now.compared(with: rows, since: "3f9a0c21").changes

        #expect(changes.entries.isEmpty, "the first two pair as they were")
        #expect(changes.removed.map(\.element.ref) == ["aaaaa4"])
    }

    @Test func anAppOffARootIsAChange() {
        var before = Self.settings
        before.elements[2].app = "SystemSettings.exe"
        var now = Self.renewed(before)
        now.elements[2].app = nil

        let changes = now.compared(with: before, since: "3f9a0c21").changes

        #expect(changes.entries.map(\.element.ref) == ["nnnnn3"] && changes.entries.first?.change == .changed)
        #expect(changes.entries.first?.fields == [.app] && changes.entries.first?.before?.app == "SystemSettings.exe")
        #expect(changes.removed.isEmpty && changes.unchanged == 7)
    }

    @Test func anAppOnARootIsItsIdentity() {
        var now = Self.renewed(Self.settings)
        now.elements[0].app = "SystemSettings.exe"

        let changes = now.compared(with: Self.settings, since: "3f9a0c21").changes

        #expect(changes.removed.map(\.element.ref) == ["aaaaa1"] && changes.removed.first?.inside == 7)
        #expect(changes.entries.count == 8 && changes.entries.allSatisfy { $0.change == .added })
    }

    @Test func theChangesSayWhereTheEarlierReadStopped() {
        var before = Self.settings
        before.elements.removeLast(2)
        before.truncation = .elements
        var now = Self.renewed(Self.settings)
        now.truncation = .time

        let changes = now.compared(with: before, since: "3f9a0c21").changes

        #expect(changes.sinceTruncation == .elements && changes.truncation == .time)
        #expect(changes.entries.map(\.element.ref) == ["nnnnn7", "nnnnn8"], "past the earlier cut, as added")
    }

    @Test func aReadHoldsATreeOrChanges() throws {
        let tree = Self.settings
        let changes = tree.compared(with: tree, since: "3f9a0c21").changes
        #expect(AccessibilityRead(id: "0a1b2c3d", mode: .full, tree: tree).isWellFormed)
        #expect(AccessibilityRead(id: "0a1b2c3d", mode: .interactive, changes: changes).isWellFormed)

        var both = AccessibilityRead(id: "0a1b2c3d", mode: .full, tree: tree)
        both.changes = changes
        var neither = both
        neither.tree = nil
        neither.changes = nil
        for wrong in [both, neither, AccessibilityRead(id: "0A1B2C3D", mode: .full, tree: tree)] {
            #expect(!wrong.isWellFormed)
        }
        let decoded = try JSONDecoder().decode(AccessibilityRead.self, from: JSONEncoder().encode(both))
        #expect(decoded == both)
    }

    @Test func theRuleSetHoldsBothSurfaces() throws {
        func make(
            scope: AccessibilityScope? = nil, ref: String? = nil, depth: Int? = nil, elements: Int? = nil,
            offscreen: Bool? = nil, mode: AccessibilityReadMode? = nil, since: String? = nil
        ) throws -> AccessibilityReadRequest {
            try AccessibilityReadRequest.make(
                scope: scope, ref: ref, depth: depth, elements: elements, offscreen: offscreen, mode: mode,
                since: since, timeout: .seconds(5))
        }
        #expect(try make() == .tree(AccessibilityTreeRequest(), mode: .full))
        #expect(try make(mode: .interactive) == .tree(AccessibilityTreeRequest(maximumDepth: 30), mode: .interactive))
        #expect(try make(mode: .skeleton) == .tree(AccessibilityTreeRequest(maximumDepth: 3), mode: .skeleton))
        #expect(
            try make(depth: 99, mode: .skeleton) == .tree(AccessibilityTreeRequest(maximumDepth: 99), mode: .skeleton))
        #expect(try make(since: "3f9a0c21") == .changes(since: "3f9a0c21", timeout: .seconds(5)))
        let wrong: [() throws -> AccessibilityReadRequest] = [
            { try make(scope: .screen, since: "3f9a0c21") }, { try make(ref: "kqzxw1", since: "3f9a0c21") },
            { try make(depth: 3, since: "3f9a0c21") }, { try make(elements: 500, since: "3f9a0c21") },
            { try make(offscreen: false, since: "3f9a0c21") }, { try make(mode: .full, since: "3f9a0c21") },
            { try make(since: "3f9a0c2") }, { try make(since: "3f9a0c210") }, { try make(since: "3F9A0C21") },
            { try make(since: "3f9a0c2g") }, { try make(depth: 0, mode: .skeleton) },
            { try make(depth: 100, mode: .skeleton) }, { try make(ref: "kqzxw1") },
        ]
        for (index, request) in wrong.enumerated() {
            #expect(throws: AccessibilityError.self, "case \(index)") { try request() }
        }
        #expect(
            try GuestRequest.accessibilityTree(make(since: "3f9a0c21")).replyDeadline == .seconds(40),
            "the changes read's own timeout")
    }

    @Test func readIDsAreEightLowercaseHexDigits() {
        for _ in 0..<100 {
            #expect(AccessibilityReadLimits.isReadID(AccessibilityReadLimits.randomReadID()))
        }
        #expect(!AccessibilityReadLimits.isReadID("0a1b2c3"))
        #expect(!AccessibilityReadLimits.isReadID("0a1b2c3dd"))
        #expect(!AccessibilityReadLimits.isReadID("0a1b2c3D"))
    }
}
