import Foundation
import OSMatesApplication
import OSMatesDomain

// screen_elements and element_action (ADR-0058, ADR-0081).
extension VirtualMachineToolbox {
    static let elementTimeouts = 1...20

    static func elementTimeout(_ arguments: [String: JSONValue]) throws -> Duration {
        let seconds = arguments["timeout_seconds"]?.intValue ?? 5
        guard elementTimeouts.contains(seconds) else {
            throw ToolError("timeout_seconds must be between 1 and 20.")
        }
        return .seconds(seconds)
    }

    // What screen_elements was given, nil for what it was not, held to the rule set both surfaces share (ADR-0142).
    static func elementRead(_ arguments: [String: JSONValue]) throws -> AccessibilityReadRequest {
        // A null is not given, as for the other arguments.
        func given<Value>(_ key: String, _ parse: (String) -> Value?, _ problem: String) throws -> Value? {
            guard let value = arguments[key], value != .null else { return nil }
            guard let parsed = value.stringValue.flatMap(parse) else { throw ToolError(problem) }
            return parsed
        }
        let scope = try given("scope", AccessibilityScope.init(rawValue:), "scope must be focused, screen or element.")
        let mode = try given(
            "mode", AccessibilityReadMode.init(rawValue:), "mode must be full, interactive or skeleton.")
        let since = try given(
            "since", { $0 }, "since must be a read id, 8 lowercase hexadecimal digits such as 3f9a0c21.")
        let timeout = try elementTimeout(arguments)
        do {
            return try AccessibilityReadRequest.make(
                scope: scope, ref: arguments["ref"]?.stringValue, depth: arguments["max_depth"]?.intValue,
                elements: arguments["max_elements"]?.intValue, offscreen: arguments["include_offscreen"]?.boolValue,
                mode: mode, since: since, timeout: timeout)
        } catch let error as AccessibilityError {
            throw ToolError(error.description)
        }
    }

    // Every box a read gives, which say the displays its elements are on.
    static func boxes(of read: AccessibilityRead) -> [ElementBox] {
        if let changes = read.changes {
            return changes.entries.compactMap(\.element.box)
        }
        return (read.tree?.elements ?? []).compactMap(\.box)
    }

    func readElements(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let machine = try await machine(named: arguments)
        _ = try display(of: machine)
        let request = try Self.elementRead(arguments)
        let kind = try CoordinateSpace.Kind(arguments)
        // The display before the tree: a resize between them can only leave the boxes a frame older than they are,
        // which pointer input refuses (ADR-0108).
        let shown = try await service.displayState(of: machine.id)
        let read = try await service.accessibilityRead(request, of: machine.id)
        guard read.displayWidth == shown.width, read.displayHeight == shown.height else {
            throw ServiceError.displayChangedSize
        }
        let frame = shown.frame
        let space = CoordinateSpace(kind, width: read.displayWidth, height: read.displayHeight)
        // An element on another display has its box in that display's coordinates (ADR-0226).
        let others = Set(Self.boxes(of: read).map(\.display)).subtracting([0])
        var found: [Int: CoordinateSpace] = [:]
        for display in others.sorted() {
            found[display] = try await coordinateSpace(kind, of: machine, display: display)
        }
        let spaces = found
        let outline = AccessibilityOutline(
            box: { (spaces[$0.display] ?? space).corners(of: $0) }, actionName: { $0.toolName })
        // Each element is charged its line and its object, OSMates' fields included, until the budget (ADR-0102).
        let entries: [(line: String, item: JSONValue)]
        let removed: [(line: String, item: JSONValue)]
        if let changes = read.changes {
            entries = changes.entries.map { (outline.line($0), outline.structured($0)) }
            removed = changes.removed.map { (outline.line($0), outline.structured($0)) }
        } else {
            entries = (read.tree?.elements ?? []).map { (outline.line($0), outline.structured($0)) }
            removed = []
        }
        let all = entries + removed
        var budget = GuestMarkup.Budget()
        let listing = GuestMarkup.listing(
            all.map(\.line), jsonSizes: all.map { Self.jsonSize($0.item) }, source: .elements, budget: &budget)
        // A cut read has no id: a comparison with it would take what the agent never received as known.
        let isCut = listing.shown < all.count
        var header =
            "Elements of \(machine.name) at frame_id \(frame), boxes [x0, y0, x1, y1] in \(space.name) coordinates, "
            + outline.summary(of: read, naming: !isCut)
        if isCut {
            header +=
                "; \(listing.shown) shown, as \(GuestMarkup.resultBudget >> 10) KiB of the guest's text fill a "
                + "result, and no readId, as the result was cut: read the rest with a region's scope element and the "
                + "ref of a container, or read with mode interactive or skeleton"
        }
        var fields: [String: JSONValue] = [
            "frameId": .string(frame.description), "coordinateSpace": .string(space.name),
            "mode": .string(read.mode.rawValue),
            "elements": GuestData.listing(entries.prefix(listing.shown).map(\.item)),
        ]
        if !isCut {
            fields["readId"] = .string(read.id)
        }
        // What was not cut has no `truncated`: no structured content holds null (ADR-0130).
        let truncation: AccessibilityTruncation?
        if let changes = read.changes {
            fields.merge(Self.counts(changes.scope, changes.walked, changes.listed, changes.elapsed)) { _, new in new }
            fields["since"] = .string(changes.since)
            fields["removed"] = GuestData.listing(removed.prefix(max(0, listing.shown - entries.count)).map(\.item))
            fields["unchanged"] = .number(Double(changes.unchanged))
            fields["sinceTruncated"] = changes.sinceTruncation.map { .string($0.rawValue) }
            truncation = changes.truncation
        } else if let tree = read.tree {
            fields.merge(Self.counts(tree.scope, tree.walked, tree.listed, tree.elapsed)) { _, new in new }
            truncation = tree.truncation
        } else {
            truncation = nil
        }
        if let truncated = isCut ? "budget" : truncation?.rawValue {
            fields["truncated"] = .string(truncated)
        }
        let empty = read.changes == nil ? "(no elements)" : "(no changes)"
        return MCPToolResult(
            content: [.text(header + ":\n" + (all.isEmpty ? empty : listing.block))],
            structuredContent: .object(fields))
    }

    private static func counts(_ scope: AccessibilityScope, _ walked: Int, _ listed: Int, _ elapsed: Milliseconds)
        -> [String: JSONValue]
    {
        [
            "scope": .string(scope.rawValue), "walked": .number(Double(walked)), "listed": .number(Double(listed)),
            "elapsed": .number(Double(elapsed.count)),
        ]
    }

    func actOnElement(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let machine = try await machine(named: arguments)
        _ = try display(of: machine)
        let name = try Self.string(arguments, "action")
        guard let kind = ElementActionKind(toolName: name) else {
            throw ToolError(
                "action must be one of \(ElementActionKind.allCases.map(\.toolName).joined(separator: ", ")).")
        }
        let action = ElementAction(
            ref: try Self.string(arguments, "ref"), kind: kind, value: arguments["value"]?.stringValue,
            timeout: try Self.elementTimeout(arguments))
        do {
            try action.validate()
        } catch let error as AccessibilityError {
            throw ToolError(error.description)
        }
        let spaceKind = try CoordinateSpace.Kind(arguments)
        let outcome = try await service.actAndVerify(action, in: machine.id)
        let (result, verification) = (outcome.result, outcome.verification)
        // Read after the action, which may have changed the display's size, on the element's display (ADR-0226).
        let display = result.element?.box?.display ?? 0
        let space = try await coordinateSpace(spaceKind, of: machine, display: display)
        let outline = AccessibilityOutline(box: { space.corners(of: $0) }, actionName: { $0.toolName })
        var text = "\(verification)"
        if let element = result.element {
            var budget = GuestMarkup.Budget()
            text +=
                "\nNow, boxes in \(space.name) coordinates:\n"
                + GuestMarkup.listing([outline.line(element)], jsonSizes: [], source: .elements, budget: &budget).block
        }
        var fields: [String: JSONValue] = [
            "pattern": .string(result.pattern.rawValue), "answered": .bool(result.isAnswered),
            "effect": .string(result.effect.rawValue), "verification": try JSONValue(encoding: verification),
            "coordinateSpace": .string(space.name),
        ]
        if let element = result.element {
            fields["element"] = GuestData.listing([outline.structured(element)])
        }
        return MCPToolResult(content: [.text(text)], structuredContent: .object(fields))
    }
}

extension ElementActionKind {
    // set_value and scroll_into_view.
    var toolName: String {
        switch self {
        case .setValue: "set_value"
        case .scrollIntoView: "scroll_into_view"
        default: rawValue
        }
    }

    init?(toolName: String) {
        guard let kind = Self.allCases.first(where: { $0.toolName == toolName }) else { return nil }
        self = kind
    }
}

extension CoordinateSpace {
    // Both corners, as screen_text gives its boxes, so input_actions takes them as they are.
    func corners(of box: ElementBox) -> [Int] {
        let start = coordinates(of: DisplayPoint(x: box.x, y: box.y))
        let end = coordinates(of: DisplayPoint(x: box.x + box.width, y: box.y + box.height))
        return [start.x, start.y, end.x, end.y]
    }
}

// The text of a tree for MCP and the CLI: a line per element indented by its depth, the guest's strings quoted and
// escaped, and cut in the text but whole in structured content. Each surface spells the actions its own way.
public struct AccessibilityOutline: Sendable {
    public static let textLimit = 200

    // Boxes as x0, y0, x1, y1 display pixels.
    public static let displayCorners: @Sendable (ElementBox) -> [Int] = { box in
        [box.x, box.y, box.x + box.width, box.y + box.height]
    }

    let box: @Sendable (ElementBox) -> [Int]
    let actionName: @Sendable (ElementActionKind) -> String

    public init(
        box: @escaping @Sendable (ElementBox) -> [Int] = displayCorners,
        actionName: @escaping @Sendable (ElementActionKind) -> String
    ) {
        self.box = box
        self.actionName = actionName
    }

    // A quote or a backslash in the guest's text is escaped too, so a name cannot end its quotes and forge the rest
    // of the line.
    static func quoted(_ text: String) -> String {
        let literal = cut(text).replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(
            of: "\"", with: "\\\"")
        return "\"" + GuestText.escaped(literal) + "\""
    }

    public func summary(of tree: AccessibilityTree) -> String {
        "scope \(tree.scope.rawValue): \(tree.listed) listed of \(tree.walked) walked in \(tree.elapsed)"
            + Self.cut(by: tree.truncation)
    }

    // The mode, the read's id unless a cut result leaves it out, and for changes their counts (ADR-0142).
    public func summary(of read: AccessibilityRead, naming: Bool = true) -> String {
        var text = "mode \(read.mode.rawValue)" + (naming ? ", read \(read.id)" : "")
        if let tree = read.tree {
            return text + ", " + summary(of: tree)
        }
        guard let changes = read.changes else { return text }
        text +=
            ", since \(changes.since): \(changes.added) added, \(changes.changed) changed, "
            + "\(changes.removed.count) removed, \(changes.unchanged) unchanged; scope \(changes.scope.rawValue): "
            + "\(changes.listed) listed of \(changes.walked) walked in \(changes.elapsed)"
            + Self.cut(by: changes.truncation)
        if let earlier = changes.sinceTruncation {
            let cut = earlier == .depth ? "was cut at the depth limit" : String(Self.cut(by: earlier).dropFirst(2))
            text += "; the earlier read \(cut), so elements past it may show as added or removed"
        }
        if changes.entries.count + changes.removedElements > changes.unchanged {
            text += "; more changed than not, so a read without since may be smaller"
        }
        return text
    }

    private static func cut(by truncation: AccessibilityTruncation?) -> String {
        switch truncation {
        case nil: ""
        case .depth?: "; cut at the depth limit, where an element says so"
        case .elements?: "; stopped at the element limit"
        case .time?: "; stopped at the time limit"
        case .size?: "; stopped at the size of an answer"
        }
    }

    public func lines(of tree: AccessibilityTree) -> [String] {
        tree.elements.isEmpty ? ["(no elements)"] : tree.elements.map(line)
    }

    public func lines(of read: AccessibilityRead) -> [String] {
        if let tree = read.tree {
            return lines(of: tree)
        }
        guard let changes = read.changes else { return [] }
        let lines = changes.entries.map(line) + changes.removed.map(line)
        return lines.isEmpty ? ["(no changes)"] : lines
    }

    public func line(_ element: AccessibilityElement) -> String {
        elementLine(element) + (element.box.map { $0.display == 0 ? "" : " on display \($0.display)" } ?? "")
    }

    private func elementLine(_ element: AccessibilityElement) -> String {
        var line = String(repeating: "  ", count: element.depth) + element.role.rawValue
        if !element.name.isEmpty {
            line += " " + Self.quoted(element.name)
        }
        if let value = element.value {
            line += " value " + Self.quoted(value) + (element.isValueCut ? " (cut)" : "")
        }
        line += " ref \(element.ref)"
        if let bounds = element.box {
            line += " [" + box(bounds).map(String.init).joined(separator: ", ") + "]"
        }
        if !element.states.isEmpty {
            line += " " + element.states.map(\.rawValue).joined(separator: ", ")
        }
        if !element.actions.isEmpty {
            line += " actions " + element.actions.map(actionName).joined(separator: ", ")
        }
        if let app = element.app {
            line += " app " + Self.quoted(app)
        }
        if let children = element.children {
            line += " " + Self.children(children) + (element.isCut ? " (cut)" : "")
        } else if element.isCut {
            line += " (children not read)"
        }
        return line
    }

    public func line(_ change: AccessibilityChange) -> String {
        switch change.change {
        case .added:
            return "+ " + line(change.element)
        case .changed:
            let before = change.before ?? AccessibilityFieldValues()
            return "~ " + line(change.element) + " (was: "
                + change.fields.map { was($0, before) }.joined(separator: ", ") + ")"
        }
    }

    public func line(_ removal: AccessibilityRemoval) -> String {
        "- " + line(removal.element) + " (\(removal.inside) inside)"
    }

    private func was(_ field: AccessibilityField, _ before: AccessibilityFieldValues) -> String {
        switch field {
        case .value: before.value.map { "value " + Self.quoted($0) } ?? "no value"
        case .valueCut: before.valueCut == true ? "value cut" : "value not cut"
        case .box: before.box.map { "box [" + box($0).map(String.init).joined(separator: ", ") + "]" } ?? "no box"
        case .states:
            (before.states ?? []).isEmpty
                ? "no states" : "states " + (before.states ?? []).map(\.rawValue).joined(separator: ", ")
        case .actions:
            (before.actions ?? []).isEmpty
                ? "no actions" : "actions " + (before.actions ?? []).map(actionName).joined(separator: ", ")
        case .app: before.app.map { "app " + Self.quoted($0) } ?? "no app"
        case .cut: before.cut == true ? "children not read" : "children read"
        case .children: before.children.map(Self.children) ?? "no count of children"
        }
    }

    private static func children(_ count: Int) -> String {
        count == 1 ? "1 child" : "\(count) children"
    }

    func structured(_ element: AccessibilityElement) -> JSONValue {
        .object(properties(of: element))
    }

    func structured(_ change: AccessibilityChange) -> JSONValue {
        var fields = properties(of: change.element)
        fields["change"] = .string(change.change.rawValue)
        if change.change == .changed {
            fields["fields"] = .array(change.fields.map { .string($0.rawValue) })
            fields["before"] = before(change.fields, change.before ?? AccessibilityFieldValues())
        }
        return .object(fields)
    }

    func structured(_ removal: AccessibilityRemoval) -> JSONValue {
        var fields = properties(of: removal.element)
        fields["inside"] = .number(Double(removal.inside))
        return .object(fields)
    }

    // The guest's strings cut and escaped as the text shows them, unquoted; the native role at 64 characters.
    private func properties(of element: AccessibilityElement) -> [String: JSONValue] {
        func shown(_ text: String, limit: Int = Self.textLimit) -> JSONValue {
            .string(GuestText.escaped(GuestMarkup.defused(Self.cut(text, limit: limit))))
        }
        var fields: [String: JSONValue] = [
            "ref": .string(element.ref), "depth": .number(Double(element.depth)),
            "role": .string(element.role.rawValue), "native": shown(element.native, limit: Self.nativeLimit),
            "name": shown(element.name), "states": .array(element.states.map { .string($0.rawValue) }),
            "actions": .array(element.actions.map { .string(actionName($0)) }),
        ]
        fields["id"] = element.identifier.map { shown($0) }
        fields["value"] = element.value.map { shown($0) }
        let valueCut = element.isValueCut || (element.value.map { $0.count > Self.textLimit } ?? false)
        fields["valueCut"] = valueCut ? .bool(true) : nil
        fields["box"] = element.box.map { .array(box($0).map { .number(Double($0)) }) }
        fields["display"] = element.box.flatMap { $0.display == 0 ? nil : .number(Double($0.display)) }
        fields["app"] = element.app.map { shown($0) }
        fields["cut"] = element.isCut ? .bool(true) : nil
        fields["children"] = element.children.map { .number(Double($0)) }
        return fields
    }

    // A field absent before is named in `fields` and left out here.
    private func before(_ changed: [AccessibilityField], _ values: AccessibilityFieldValues) -> JSONValue {
        func shown(_ text: String) -> JSONValue {
            .string(GuestText.escaped(GuestMarkup.defused(Self.cut(text))))
        }
        var fields: [String: JSONValue] = [:]
        for field in changed {
            let value: JSONValue? =
                switch field {
                case .value: values.value.map(shown)
                case .valueCut: values.valueCut.map(JSONValue.bool)
                case .box: values.box.map { .array(box($0).map { .number(Double($0)) }) }
                case .states: values.states.map { .array($0.map { .string($0.rawValue) }) }
                case .actions: values.actions.map { .array($0.map { .string(actionName($0)) }) }
                case .app: values.app.map(shown)
                case .cut: values.cut.map(JSONValue.bool)
                case .children: values.children.map { .number(Double($0)) }
                }
            fields[field.rawValue] = value
        }
        return .object(fields)
    }

    static let nativeLimit = 64

    static func cut(_ text: String, limit: Int = textLimit) -> String {
        text.count > limit ? String(text.prefix(limit)) + "…" : text
    }
}
