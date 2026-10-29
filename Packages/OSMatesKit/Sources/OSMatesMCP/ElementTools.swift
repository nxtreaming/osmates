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

    func readElements(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let machine = try await machine(named: arguments)
        _ = try display(of: machine)
        guard let scope = AccessibilityScope(rawValue: arguments["scope"]?.stringValue ?? "focused") else {
            throw ToolError("scope must be focused, screen or element.")
        }
        let request = AccessibilityTreeRequest(
            scope: scope, ref: arguments["ref"]?.stringValue,
            maximumDepth: arguments["max_depth"]?.intValue ?? AccessibilityLimits.defaultDepth,
            maximumElements: arguments["max_elements"]?.intValue ?? AccessibilityLimits.defaultElements,
            includesOffscreen: arguments["include_offscreen"]?.boolValue ?? false,
            timeout: try Self.elementTimeout(arguments))
        do {
            try request.validate()
        } catch let error as AccessibilityError {
            throw ToolError(error.description)
        }
        let kind = try CoordinateSpace.Kind(arguments)
        // The display before the tree: a resize between them can only leave the boxes a frame older than they are,
        // which pointer input refuses (ADR-0108).
        let shown = try await service.displayState(of: machine.id)
        let tree = try await service.accessibilityTree(request, of: machine.id)
        guard tree.displayWidth == shown.width, tree.displayHeight == shown.height else {
            throw ServiceError.displayChangedSize
        }
        let frame = shown.frame
        let space = CoordinateSpace(kind, width: tree.displayWidth, height: tree.displayHeight)
        let outline = AccessibilityOutline(box: { space.corners(of: $0) }, actionName: { $0.toolName })
        // Each element is charged its line and its object, OSMates' fields included, until the budget (ADR-0102).
        let items = tree.elements.map { outline.structured($0) }
        var budget = GuestMarkup.Budget()
        let listing = GuestMarkup.listing(
            tree.elements.map(outline.line), jsonSizes: items.map(Self.jsonSize), source: .elements, budget: &budget)
        let isCut = listing.shown < tree.elements.count
        var header =
            "Elements of \(machine.name) at frame_id \(frame), boxes [x0, y0, x1, y1] in \(space.name) coordinates, "
            + "\(outline.summary(of: tree))"
        if isCut {
            header +=
                "; \(listing.shown) shown, as \(GuestMarkup.resultBudget >> 10) KiB of the guest's text fill a "
                + "result: read the rest with a region's scope element and the ref of a container"
        }
        return MCPToolResult(
            content: [.text(header + ":\n" + (tree.elements.isEmpty ? "(no elements)" : listing.block))],
            structuredContent: [
                "frame_id": .string(frame.description), "coordinate_space": .string(space.name),
                "scope": .string(tree.scope.rawValue), "walked": .number(Double(tree.walked)),
                "listed": .number(Double(tree.listed)),
                "truncated": isCut ? "budget" : tree.truncation.map { .string($0.rawValue) } ?? .null,
                "elapsed_ms": .number(Double(AccessibilityOutline.milliseconds(tree.elapsed))),
                "elements": GuestData.listing(Array(items.prefix(listing.shown))),
            ])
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
        // Read after the action, which may have changed the display's size.
        let space = try await coordinateSpace(spaceKind, of: machine)
        let outline = AccessibilityOutline(box: { space.corners(of: $0) }, actionName: { $0.toolName })
        var text = "\(verification)"
        if let element = result.element {
            var budget = GuestMarkup.Budget()
            text +=
                "\nNow, boxes in \(space.name) coordinates:\n"
                + GuestMarkup.listing([outline.line(element)], jsonSizes: [], source: .elements, budget: &budget).block
        }
        return MCPToolResult(
            content: [.text(text)],
            structuredContent: [
                "pattern": .string(result.pattern.rawValue), "answered": .bool(result.isAnswered),
                "effect": .string(result.effect.rawValue), "verification": try JSONValue(encoding: verification),
                "coordinate_space": .string(space.name),
                "element": result.element.map { GuestData.listing([outline.structured($0)]) } ?? .null,
            ])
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

    public static func milliseconds(_ duration: Duration) -> Int64 {
        let (seconds, attoseconds) = duration.components
        return seconds * 1000 + attoseconds / 1_000_000_000_000_000
    }

    // A quote or a backslash in the guest's text is escaped too, so a name cannot end its quotes and forge the rest
    // of the line.
    static func quoted(_ text: String) -> String {
        let literal = cut(text).replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(
            of: "\"", with: "\\\"")
        return "\"" + GuestText.escaped(literal) + "\""
    }

    public func summary(of tree: AccessibilityTree) -> String {
        var text =
            "scope \(tree.scope.rawValue): \(tree.listed) listed of \(tree.walked) walked in "
            + "\(Self.milliseconds(tree.elapsed)) ms"
        switch tree.truncation {
        case nil: break
        case .depth?: text += "; cut at the depth limit, where an element says so"
        case .elements?: text += "; stopped at the element limit"
        case .time?: text += "; stopped at the time limit"
        case .size?: text += "; stopped at the size of an answer"
        }
        return text
    }

    public func lines(of tree: AccessibilityTree) -> [String] {
        tree.elements.isEmpty ? ["(no elements)"] : tree.elements.map(line)
    }

    public func line(_ element: AccessibilityElement) -> String {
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
        if element.isCut {
            line += " (children not read)"
        }
        return line
    }

    // The guest's strings cut and escaped as the text shows them, unquoted; the native role at 64 characters.
    func structured(_ element: AccessibilityElement) -> JSONValue {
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
        fields["value_cut"] = valueCut ? .bool(true) : nil
        fields["box"] = element.box.map { .array(box($0).map { .number(Double($0)) }) }
        fields["app"] = element.app.map { shown($0) }
        fields["cut"] = element.isCut ? .bool(true) : nil
        return .object(fields)
    }

    static let nativeLimit = 64

    static func cut(_ text: String, limit: Int = textLimit) -> String {
        text.count > limit ? String(text.prefix(limit)) + "…" : text
    }
}
