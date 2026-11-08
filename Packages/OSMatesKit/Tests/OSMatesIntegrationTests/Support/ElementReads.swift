import Foundation
import OSMatesDomain
import Testing

// A guest's controls read and acted on with the CLI, in Windows, macOS and a Linux desktop (ADR-0058, ADR-0081,
// ADR-0146), in each mode and as changes (ADR-0142).
struct ElementRead {
    var read: AccessibilityRead
    var roundTrip: Duration
    // Of the CLI's JSON, which the run keeps for counting tokens.
    var json: Data

    // A read in a mode; a read of changes has none.
    var tree: AccessibilityTree {
        read.tree
            ?? AccessibilityTree(
                displayWidth: read.displayWidth, displayHeight: read.displayHeight, scope: .focused, elements: [],
                walked: 0)
    }

    var elapsed: Milliseconds {
        read.tree?.elapsed ?? read.changes?.elapsed ?? .milliseconds(0)
    }

    func summary(_ what: String) -> String {
        if let changes = read.changes {
            return "\(what): read \(read.id) since \(changes.since) in mode \(read.mode.rawValue), \(changes.added) "
                + "added, \(changes.changed) changed, \(changes.removed.count) removed, \(changes.unchanged) "
                + "unchanged, \(changes.elapsed) in the guest, \(roundTrip) through the CLI."
        }
        return "\(what): read \(read.id) in mode \(read.mode.rawValue), \(tree.listed) listed of \(tree.walked) "
            + "walked, scope \(tree.scope.rawValue), truncated \(tree.truncation?.rawValue ?? "no"), \(tree.elapsed) "
            + "in the guest, \(roundTrip) through the CLI."
    }
}

extension AccessibilityTree {
    // The elements of the first root whose app is `app`, up to the next root.
    func window(of app: String) -> ArraySlice<AccessibilityElement>? {
        guard
            let start = elements.firstIndex(where: {
                $0.depth == 0 && $0.app?.caseInsensitiveCompare(app) == .orderedSame
            })
        else { return nil }
        let end = elements[(start + 1)...].firstIndex { $0.depth == 0 } ?? elements.endIndex
        return elements[start..<end]
    }
}

extension IntegrationEnvironment {
    func elements(
        of name: String, _ options: [String] = [], mode: AccessibilityReadMode? = nil, since: String? = nil
    ) throws -> ElementRead {
        var arguments = ["vm", "elements", name, "--json"] + options
        arguments += mode.map { ["--mode", $0.rawValue] } ?? []
        arguments += since.map { ["--since", $0] } ?? []
        let started = ContinuousClock.now
        let output = try Self.run(cli, arguments)
        let json = Data(output.utf8)
        let read = try JSONDecoder().decode(AccessibilityRead.self, from: json)
        return ElementRead(read: read, roundTrip: ContinuousClock.now - started, json: json)
    }

    // The lines the CLI prints under its summary.
    func elementLines(of name: String, _ options: [String]) throws -> [String] {
        Array(
            try Self.run(cli, ["vm", "elements", name] + options).split(separator: "\n").dropFirst().map(String.init))
    }

    func act(_ name: String, _ ref: String, _ action: String, _ value: String? = nil) throws -> String {
        try Self.run(cli, ["vm", "act", name, ref, action] + (value.map { [$0] } ?? []))
    }

    // A line of OCR text inside an element's box.
    func reads(_ text: String, inside box: ElementBox, of name: String) throws -> Bool {
        try screenLines(of: name).contains { line in
            line.text.contains(text) && line.x >= box.x && line.y >= box.y && line.x + line.width <= box.x + box.width
                && line.y + line.height <= box.y + box.height
        }
    }
}

// Lean element reads on one window, the same in Windows, macOS and a Linux desktop: 10 reads in each mode and of changes
// with their sizes and medians, the rules each mode holds, the change one action makes, one read through MCP and the
// CLI, and a read too old to compare with (ADR-0142). Each read's JSON and text go to the run's attachments, for the
// tokens counted offline.
struct LeanElementReads {
    let environment: IntegrationEnvironment
    let machine: String
    let session: MCPSession
    static let reads = 10

    static func median(_ values: [Duration]) -> Duration {
        let sorted = values.sorted()
        return sorted.isEmpty ? .zero : sorted[sorted.count / 2]
    }

    // Tells the elements apart without their refs, which every read renews.
    static func identities(_ elements: some Sequence<AccessibilityElement>) -> [String] {
        elements.map { "\($0.depth) \($0.role.rawValue) \($0.native) \($0.name)" }
    }

    static func withoutRefs(_ line: String) -> String {
        line.replacing(/\ ref [a-z]{5}[0-9]+/, with: " ref _")
    }

    // `act` changes the window, from a full read of it, and returns what the change must list.
    func check(_ window: String, act: (AccessibilityTree) throws -> (AccessibilityChanges) -> Bool) async throws {
        let label = "\(machine)-\(window)"
        var first: ElementRead?
        var last: [AccessibilityReadMode: ElementRead] = [:]
        for mode in AccessibilityReadMode.allCases {
            var series: [ElementRead] = []
            for _ in 0..<Self.reads {
                series.append(try environment.elements(of: machine, mode: mode))
            }
            let text = try environment.elementLines(of: machine, ["--mode", mode.rawValue])
            Attachment.record(series[0].json, named: "\(label)-\(mode.rawValue).json")
            Attachment.record(Data(text.joined(separator: "\n").utf8), named: "\(label)-\(mode.rawValue).txt")
            first = first ?? series.first
            last[mode] = series.last
            print(
                "Element reads \(label) \(mode.rawValue): \(series[0].tree.listed) elements, \(series[0].json.count) bytes of "
                    + "JSON, \(text.joined(separator: "\n").utf8.count) of text; medians of \(Self.reads) reads "
                    + "\(Self.median(series.map(\.elapsed.duration))) in the guest, "
                    + "\(Self.median(series.map(\.roundTrip))) through the CLI.")
            if mode == .skeleton {
                try checkRegion(of: try #require(series.last).tree, label)
            }
        }
        let full = try #require(last[.full]).tree
        let interactive = try #require(last[.interactive]).tree
        // Roots, the focused element and the elements an action operates, as the full read has them.
        #expect(
            Self.identities(full.elements.filter(\.isInteractive)).map { $0.drop { $0 != " " } }
                == Self.identities(interactive.elements).map { $0.drop { $0 != " " } }, "\(label) interactive")
        #expect(interactive.elements.allSatisfy { $0.depth == 0 || $0.isInteractive }, "\(label) interactive")

        // Each read of changes names the one before it, as a machine keeps its last 8 reads; every `vm elements`,
        // text or --ref too, is one of them, so the series' reads are long gone.
        var base = try environment.elements(of: machine, mode: .interactive).read.id
        var changes: [ElementRead] = []
        for _ in 0..<Self.reads {
            let read = try environment.elements(of: machine, since: base)
            changes.append(read)
            base = read.read.id
        }
        Attachment.record(changes[0].json, named: "\(label)-since.json")
        print(
            "Element reads \(label) since: \(changes[0].json.count) bytes of JSON; medians of \(Self.reads) reads "
                + "\(Self.median(changes.map(\.elapsed.duration))) in the guest, "
                + "\(Self.median(changes.map(\.roundTrip))) through the CLI.")
        for read in changes {
            let listed = read.read.changes.map { $0.entries.count + $0.removed.count } ?? -1
            #expect(listed == 0, "\(read.summary("\(label) unchanged"))")
        }

        try checkSurfaces(label)

        // The change one action makes, smaller than the window read whole.
        let before = try environment.elements(of: machine, mode: .interactive)
        let expected = try act(try environment.elements(of: machine).tree)
        let after = try environment.elements(of: machine, since: before.read.id)
        let whole = try environment.elements(of: machine)
        Attachment.record(after.json, named: "\(label)-since-action.json")
        Attachment.record(whole.json, named: "\(label)-after-action.json")
        print(
            after.summary("Element reads \(label) after the action")
                + " \(after.json.count) of \(whole.json.count) bytes.")
        let listed = try #require(after.read.changes)
        #expect(expected(listed), "\(after.summary(label))")
        #expect(after.json.count < whole.json.count)

        // The first read is more than 8 reads ago.
        let old = try #require(first).read.id
        let gone = environment.failure(["vm", "elements", machine, "--since", old])
        #expect(gone?.contains("Element read \(old) cannot be compared with") == true, "\(gone ?? "it compared")")
    }

    // The deepest shown element with children lists that many by its ref.
    private func checkRegion(of skeleton: AccessibilityTree, _ label: String) throws {
        let deepest = try #require(
            skeleton.elements.filter { ($0.children ?? 0) > 0 && !$0.isCut }.max { $0.depth < $1.depth },
            "\(label): no skeleton node with children")
        let region = try environment.elements(of: machine, ["--ref", deepest.ref, "--depth", "1"])
        #expect(
            region.tree.elements.count { $0.depth == 1 } == deepest.children,
            "\(label) \(deepest.role.rawValue) \(deepest.name): \(deepest.children ?? 0) children")
    }

    // One read through MCP compared through the CLI, which lists the same lines; the CLI's read is not the session's.
    private func checkSurfaces(_ label: String) throws {
        let listing = try session.call("screen_elements", ["vm": machine, "mode": "interactive"])
        let structured = listing["structuredContent"] as? [String: Any]
        let text = MCPSession.text(of: listing)
        Attachment.record(Data(text.utf8), named: "\(label)-mcp-interactive.txt")
        if let id = structured?["read_id"] as? String {
            let since = try environment.elements(of: machine, since: id)
            #expect(since.read.changes?.entries.isEmpty == true && since.read.changes?.removed.isEmpty == true)
        } else {
            Issue.record("\(label): the interactive read through MCP has no read_id: \(text.prefix(300))")
        }
        let served = text.split(separator: "\n").drop { !$0.hasPrefix("<guest-data") }.dropFirst()
            .prefix { $0 != "</guest-data>" }.map { Self.withoutRefs(String($0)) }
        let printed = try environment.elementLines(of: machine, ["--mode", "interactive"]).map {
            Self.withoutRefs(
                $0.replacing("set-value", with: "set_value").replacing("scroll-into-view", with: "scroll_into_view"))
        }
        #expect(served == printed, "\(label): MCP and the CLI list the same lines")
        let own = try environment.elements(of: machine, mode: .interactive)
        let refused = try session.call("screen_elements", ["vm": machine, "since": own.read.id])
        let error = (refused["structuredContent"] as? [String: Any])?["error"] as? [String: Any]
        #expect(error?["code"] as? String == "noSuchElementRead", "\(MCPSession.text(of: refused))")
    }
}
