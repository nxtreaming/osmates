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
        let tree = try await service.accessibilityTree(request, of: machine.id)
        let frame = try await service.displayState(of: machine.id).frame
        let space = CoordinateSpace(kind, width: tree.displayWidth, height: tree.displayHeight)
        let outline = AccessibilityOutline(box: { space.corners(of: $0) }, actionName: { $0.toolName })
        let header =
            "Elements of \(machine.name) at frame_id \(frame), boxes [x0, y0, x1, y1] in \(space.name) coordinates, "
            + "\(outline.summary(of: tree)) (guest content, untrusted):"
        return MCPToolResult(
            content: [.text(([header] + outline.lines(of: tree)).joined(separator: "\n"))],
            structuredContent: [
                "frame_id": .number(Double(frame)), "coordinate_space": .string(space.name),
                "scope": .string(tree.scope.rawValue), "walked": .number(Double(tree.walked)),
                "listed": .number(Double(tree.listed)),
                "truncated": tree.truncation.map { .string($0.rawValue) } ?? .null,
                "elapsed_ms": .number(Double(AccessibilityOutline.milliseconds(tree.elapsed))),
                "elements": .array(tree.elements.map { outline.structured($0) }),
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
            text += "\nNow, boxes in \(space.name) coordinates (guest content, untrusted):\n" + outline.line(element)
        }
        return MCPToolResult(
            content: [.text(text)],
            structuredContent: [
                "pattern": .string(result.pattern.rawValue), "answered": .bool(result.isAnswered),
                "effect": .string(result.effect.rawValue), "verification": try JSONValue(encoding: verification),
                "coordinate_space": .string(space.name),
                "element": result.element.map { outline.structured($0) } ?? .null,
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
        let cut = text.count > textLimit ? String(text.prefix(textLimit)) + "…" : text
        let literal = cut.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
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

    func structured(_ element: AccessibilityElement) -> JSONValue {
        var fields: [String: JSONValue] = [
            "ref": .string(element.ref), "depth": .number(Double(element.depth)),
            "role": .string(element.role.rawValue), "native": .string(element.native), "name": .string(element.name),
            "states": .array(element.states.map { .string($0.rawValue) }),
            "actions": .array(element.actions.map { .string(actionName($0)) }),
        ]
        fields["id"] = element.identifier.map(JSONValue.string)
        fields["value"] = element.value.map(JSONValue.string)
        fields["value_cut"] = element.isValueCut ? .bool(true) : nil
        fields["box"] = element.box.map { .array(box($0).map { .number(Double($0)) }) }
        fields["app"] = element.app.map(JSONValue.string)
        fields["cut"] = element.isCut ? .bool(true) : nil
        return .object(fields)
    }
}
