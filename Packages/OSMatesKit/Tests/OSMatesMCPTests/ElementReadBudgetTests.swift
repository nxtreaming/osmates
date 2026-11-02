import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// screen_elements on trees recorded from real windows, in every mode and across an action, each read held to its
// mode's ceiling; CI shows each line as an annotation, as it does tools/list's (ADR-0142, ADR-0120).
@Suite(.timeLimit(.minutes(1))) struct ElementReadBudgetTests {
    // Each as `vm elements --json` printed it, with names and addresses replaced.
    static let windows = ["windows-settings", "windows-settings-after", "windows-file-explorer-system32"]
    // A window with its `-after` tree, one action later.
    static let actions = ["windows-settings"]

    static func tree(_ name: String) throws -> AccessibilityTree {
        let url = try #require(Bundle.module.url(forResource: "Fixtures/Elements/\(name)", withExtension: "json"))
        return try JSONDecoder().decode(AccessibilityTree.self, from: Data(contentsOf: url))
    }

    // A running machine whose display is the tree's and whose guest answers it.
    static func reader(_ tree: AccessibilityTree) async throws -> (Harness, FakeMachineControl) {
        let display = DisplaySpec(width: tree.displayWidth, height: tree.displayHeight)
        let control = FakeMachineControl(display: display)
        control.guest.accessibilityTree = tree
        let harness = Harness(control: control)
        var spec = VirtualMachineSpec(
            name: "windows", cpuCount: 2, memorySize: 4 << 30,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/Image"), commandLine: "")), display: display)
        spec.id = VirtualMachineID()
        _ = try await harness.supervisor.start(spec)
        _ = try await harness.supervisor.checkIn(spec.id, worker: 7, control: control)
        try await harness.supervisor.report(.running, detail: nil, for: spec.id)
        return (harness, control)
    }

    static func read(_ harness: Harness, _ arguments: [String: JSONValue]) async throws -> JSONValue {
        let result = try await harness.callTool(
            "screen_elements", .object(arguments.merging(["vm": "windows"]) { $1 }))
        #expect(result["isError"] != true, "\(text(result))")
        return result
    }

    static func text(_ result: JSONValue) -> String {
        (result["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
    }

    // The larger of the text and the structured content, as GuestMarkup charges a read.
    static func size(_ result: JSONValue) -> Int {
        let structured = result["structuredContent"].flatMap(StdioTransport.encoded)?.count ?? 0
        return max(text(result).utf8.count, structured)
    }

    static func listed(_ result: JSONValue, _ key: String = "elements") -> [JSONValue] {
        result["structuredContent"]?[key]?["guest_data"]?.arrayValue ?? []
    }

    // ::error past the ceiling fails the test as tools/list's does.
    static func report(_ what: String, _ bytes: Int, ceiling: Int?, _ detail: String) {
        let fits = ceiling.map { bytes <= $0 } ?? true
        let of = ceiling.map { " of \($0)" } ?? ""
        print("::\(fits ? "notice" : "error") title=element read budget::\(what): \(bytes)\(of) bytes, \(detail)")
        #expect(fits, "\(what) is \(bytes) bytes")
    }

    @Test(arguments: windows, AccessibilityReadMode.allCases)
    func eachReadFitsItsBudget(_ window: String, _ mode: AccessibilityReadMode) async throws {
        let tree = try Self.tree(window)
        let (harness, _) = try await Self.reader(tree)

        let result = try await Self.read(harness, ["mode": .string(mode.rawValue)])

        let shown = Self.listed(result).count
        let cut = result["structuredContent"]?["truncated"] == "budget" ? ", cut at the result's budget" : ""
        Self.report(
            "\(window) \(mode.rawValue)", Self.size(result), ceiling: ElementReadRules.ceiling(of: mode),
            "\(shown) of \(tree.elements.count) elements\(cut)")
        #expect(mode == .full || cut.isEmpty, "a lean read is never cut")
    }

    @Test(arguments: actions, AccessibilityReadMode.allCases)
    func theChangesAcrossAnActionFitTheirBudget(_ window: String, _ mode: AccessibilityReadMode) async throws {
        let (harness, control) = try await Self.reader(try Self.tree(window))
        let before = try await Self.read(harness, ["mode": .string(mode.rawValue)])
        let id = try #require(before["structuredContent"]?["read_id"]?.stringValue, "the read before is not cut")
        control.guest.accessibilityTree = try Self.tree("\(window)-after")

        let result = try await Self.read(harness, ["since": .string(id)])

        let entries = Self.listed(result)
        let added = entries.count { $0["change"] == "added" }
        Self.report(
            "\(window) to \(window)-after, changes in \(mode.rawValue)", Self.size(result),
            ceiling: ElementReadRules.changes,
            "\(added) added, \(entries.count - added) changed, \(Self.listed(result, "removed").count) removed")
        #expect(!entries.isEmpty && result["structuredContent"]?["truncated"] != "budget")
        #expect(result["structuredContent"]?["read_id"] != nil)
    }

    @Test(arguments: windows)
    func leanReadsAreSmallerThanTheWholeTree(_ window: String) async throws {
        let (harness, _) = try await Self.reader(try Self.tree(window))

        let full = Self.size(try await Self.read(harness, [:]))

        for mode in [AccessibilityReadMode.interactive, .skeleton] {
            let lean = Self.size(try await Self.read(harness, ["mode": .string(mode.rawValue)]))
            #expect(lean < full, "\(window) \(mode.rawValue): \(lean) of \(full) bytes")
        }
    }

    @Test(arguments: windows, AccessibilityReadMode.allCases)
    func anUnchangedWindowHasNoChanges(_ window: String, _ mode: AccessibilityReadMode) async throws {
        let (harness, _) = try await Self.reader(try Self.tree(window))
        let first = try await Self.read(harness, ["mode": .string(mode.rawValue)])
        guard let id = first["structuredContent"]?["read_id"]?.stringValue else {
            #expect(mode == .full, "only a full read is cut")
            return
        }

        let again = try await Self.read(harness, ["since": .string(id)])

        #expect(Self.listed(again).isEmpty && Self.listed(again, "removed").isEmpty)
        #expect(again["structuredContent"]?["unchanged"] == first["structuredContent"]?["listed"])
        #expect(Self.size(again) < 1024, "\(Self.size(again)) bytes")
    }

    @Test(arguments: windows)
    func interactiveOfRecordedWindowsKeepsOnlyTheRule(_ window: String) async throws {
        let tree = try Self.tree(window)
        let (harness, _) = try await Self.reader(tree)

        let listed = Self.listed(try await Self.read(harness, ["mode": "interactive"]))
        let refs = listed.compactMap { $0["ref"]?.stringValue }

        #expect(refs == tree.elements.filter(\.isInteractive).map(\.ref))
        var depths: [Int] = []
        for (index, element) in tree.elements.enumerated() where refs.contains(element.ref) {
            let operates = element.actions.contains { ElementActionKind.operating.contains($0) }
            #expect(element.depth == 0 || element.states.contains(.focused) || operates, "\(element.ref)")
            // Its kept ancestors, found walking back to each nearer one.
            var above = 0
            var depth = element.depth
            for earlier in tree.elements[..<index].reversed() where earlier.depth < depth {
                depth = earlier.depth
                above += earlier.isInteractive ? 1 : 0
            }
            depths.append(above)
        }
        #expect(listed.compactMap { $0["depth"]?.intValue } == depths)
    }

    // A control left out takes only focus or scroll_into_view; one that is not read-only would reopen the rule.
    @Test(arguments: windows)
    func aLeftOutControlIsAReadOnlyCell(_ window: String) throws {
        let controls: Set<AccessibilityRole> = [
            .button, .checkbox, .combobox, .link, .menuitem, .radio, .slider, .spinbutton, .switch, .tab, .textbox,
            .treeitem,
        ]
        let weak: Set<ElementActionKind> = [.focus, .scrollIntoView]
        let left = try Self.tree(window).elements.filter { element in
            !element.isInteractive && controls.contains(element.role) && !element.actions.isEmpty
                && Set(element.actions).isSubset(of: weak)
        }

        print("\(window): \(left.count) controls left out, each taking only focus or scroll_into_view")
        for element in left {
            #expect(element.states.contains(.readOnly), "\(window) \(element.role.rawValue) \(element.name)")
        }
    }

    @Test func theDefaultSkeletonShowsNavigationAndContent() async throws {
        let (explorer, _) = try await Self.reader(try Self.tree("windows-file-explorer-system32"))
        let folder = Self.listed(try await Self.read(explorer, ["mode": "skeleton"]))
        for region in ["Control Host", "Shell Folder View"] {
            let node = try #require(folder.first { $0["name"] == .string(region) }, "\(region)")
            #expect(node["depth"] == 3 && (node["children"]?.intValue ?? 0) > 0, "\(node)")
        }

        let (settings, _) = try await Self.reader(try Self.tree("windows-settings"))
        let pages = Self.listed(try await Self.read(settings, ["mode": "skeleton"]))
        let generic = try #require(
            pages.firstIndex { $0["role"] == "generic" && $0["depth"] == 2 && $0["children"] == 4 }, "the generic")
        let under = pages[(generic + 1)...].prefix { ($0["depth"]?.intValue ?? 0) > 2 }
        let navigation = try #require(under.first { $0["role"] == "window" }, "the navigation")
        let content = try #require(under.first { $0["role"] == "group" }, "the content")
        #expect(navigation["depth"] == 3 && navigation["children"] == 3)
        #expect(content["depth"] == 3 && content["children"] == 1)
    }

    @Test(arguments: windows)
    func skeletonsOfRecordedWindowsCountEveryShownParent(_ window: String) async throws {
        let tree = try Self.tree(window)
        let (harness, _) = try await Self.reader(tree)

        let shown = Self.listed(try await Self.read(harness, ["mode": "skeleton"]))

        let depth = AccessibilityReadLimits.defaultSkeletonDepth
        #expect(shown.map { $0["ref"]?.stringValue } == tree.elements.filter { $0.depth <= depth }.map(\.ref))
        for (index, element) in tree.elements.enumerated() where element.depth <= depth {
            let children = tree.elements[(index + 1)...].prefix { $0.depth > element.depth }.count {
                $0.depth == element.depth + 1
            }
            let node = shown.first { $0["ref"] == .string(element.ref) }
            #expect(node?["children"]?.intValue == children, "\(window) \(element.ref)")
        }
    }
}
