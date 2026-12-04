import Foundation
import OSMatesDomain

// One step of an `input_actions` call, in display pixels.
enum InputStep: Equatable {
    case perform([InputAction])
    // Keys and modifiers held down for a while, then let up.
    case hold([Key], Duration)
    case wait(Duration)
    // A press, a click or a scroll where the pointer already is.
    case atPointer(PointerAction)
    case cursorPosition
    case screenshot(region: DisplayRegion?)

    var isInput: Bool {
        switch self {
        case .perform, .hold, .atPointer: true
        case .wait, .cursorPosition, .screenshot: false
        }
    }

    // What the step performs, for the call's typing bound (ADR-0066): an action at the pointer counts the same anywhere.
    var inputActions: [InputAction] {
        switch self {
        case .perform(let actions): actions
        case .hold(let keys, _): keys.map(InputAction.keyDown) + keys.map(InputAction.keyUp)
        case .atPointer(let action): [action.action(at: DisplayPoint(x: 0, y: 0))]
        case .wait, .cursorPosition, .screenshot: []
        }
    }
}

enum PointerAction: Equatable {
    case click(MouseButton, count: Int, modifiers: Set<KeyModifier>)
    case button(MouseButton, isDown: Bool)
    case scroll(deltaX: Double, deltaY: Double, modifiers: Set<KeyModifier>)

    func action(at point: DisplayPoint) -> InputAction {
        switch self {
        case .click(let button, let count, let modifiers):
            .click(at: point, button: button, count: count, modifiers: modifiers)
        case .button(let button, let isDown):
            isDown ? .buttonDown(button, at: point) : .buttonUp(button, at: point)
        case .scroll(let deltaX, let deltaY, let modifiers):
            .scroll(at: point, deltaX: deltaX, deltaY: deltaY, modifiers: modifiers)
        }
    }
}

struct DisplayRegion: Equatable {
    var x: Int
    var y: Int
    var width: Int
    var height: Int
}

// The action vocabularies of Anthropic's computer toolset, OpenAI's computer tool and Gemini's computer use, in one
// (ADR-0036): the same action names, parameters and key names, whichever the model knows.
enum InputVocabulary {
    static let actions = [
        "key", "keypress", "hotkey", "key_combination", "press_key", "key_down", "key_up", "hold_key", "type",
        "type_text_at", "mouse_move", "move", "hover_at", "left_click", "right_click", "middle_click", "double_click",
        "triple_click", "click", "click_at", "left_mouse_down", "left_mouse_up", "mouse_down", "mouse_up",
        "left_click_drag", "drag", "drag_and_drop", "scroll", "scroll_at", "scroll_document", "wait", "wait_5_seconds",
        "cursor_position", "screenshot", "take_screenshot", "zoom",
    ]
    // The actions whose coordinates are read against the display: a pointer action or a zoom (ADR-0108).
    static let displayActions: Set<String> = [
        "type_text_at", "mouse_move", "move", "hover_at", "left_click", "right_click", "middle_click", "double_click",
        "triple_click", "click", "click_at", "left_mouse_down", "left_mouse_up", "mouse_down", "mouse_up",
        "left_click_drag", "drag", "drag_and_drop", "scroll", "scroll_at", "scroll_document", "zoom",
    ]
    static let maximumRepeat = 100
    static let defaultNotches = 3.0
    // Gemini's default scroll, in pixels.
    static let defaultMagnitude = 300.0

    // `isMac` chooses Command for Select All when typing over a field's text. A drag's points after its first are read
    // against `endSpace`, its end display's, when it has one (ADR-0226).
    static func steps(
        for action: JSONValue, in space: CoordinateSpace, endSpace: CoordinateSpace? = nil, isMac: Bool
    ) throws -> [InputStep] {
        let kind = action["action"]?.stringValue ?? ""
        let fields = Fields(action: action, kind: kind, space: space, endSpace: endSpace ?? space)
        switch kind {
        case "key":
            let combinations = try fields.text().split(separator: " ").map { try keystroke(String($0)) }
            let times = try fields.repeatCount()
            return [.perform(Array(repeating: combinations.map(InputAction.press), count: times).flatMap { $0 })]
        case "keypress", "hotkey":
            let names = try fields.strings("keys")
            guard let keystroke = Keystroke(keys: names) else {
                throw ToolError("\(names) are not keys pressed together, such as [\"ctrl\", \"c\"].")
            }
            return [.perform([.press(keystroke)])]
        case "key_combination", "press_key":
            let text = try fields.string(kind == "press_key" ? "key" : "keys")
            return [.perform([.press(try keystroke(text))])]
        case "key_down", "key_up":
            let name = try fields.string("key")
            guard let key = Key(name: name) else { throw ToolError("\"\(name)\" is not a key.") }
            return [.perform([kind == "key_down" ? .keyDown(key) : .keyUp(key)])]
        case "hold_key":
            let pressed = try keystroke(try fields.text())
            let keys = KeyModifier.allCases.filter(pressed.modifiers.contains).map(\.key) + [pressed.key]
            return [.hold(keys, try fields.duration(default: 1))]
        case "type":
            return [
                .perform([.type(try fields.text())] + (fields.bool("press_enter") ? [.press(Keystroke(.return))] : []))
            ]
        case "type_text_at":
            let point = try fields.point()
            var actions: [InputAction] = [.click(at: point, button: .left, count: 1, modifiers: [])]
            if fields.bool("clear_before_typing", default: true) {
                actions += [
                    .press(Keystroke(.a, modifiers: [isMac ? .command : .control])), .press(Keystroke(.delete)),
                ]
            }
            actions.append(.type(try fields.text()))
            if fields.bool("press_enter", default: true) {
                actions.append(.press(Keystroke(.return)))
            }
            return [.perform(actions)]
        case "mouse_move", "move", "hover_at":
            let point = try fields.point()
            let modifiers = try fields.modifiers()
            let keys = KeyModifier.allCases.filter(modifiers.contains).map(\.key)
            return [
                .perform(keys.map(InputAction.keyDown) + [.move(to: point)] + keys.reversed().map(InputAction.keyUp))
            ]
        case "left_click", "right_click", "middle_click", "double_click", "triple_click", "click", "click_at":
            let button = try fields.button(for: kind)
            let count = kind == "double_click" ? 2 : kind == "triple_click" ? 3 : 1
            let click = PointerAction.click(button, count: count, modifiers: try fields.modifiers())
            return [try fields.optionalPoint().map { .perform([click.action(at: $0)]) } ?? .atPointer(click)]
        case "left_mouse_down", "left_mouse_up", "mouse_down", "mouse_up":
            let press = PointerAction.button(
                kind.hasPrefix("left_") ? .left : try fields.button(for: kind), isDown: kind.hasSuffix("down"))
            return [try fields.optionalPoint().map { .perform([press.action(at: $0)]) } ?? .atPointer(press)]
        case "left_click_drag", "drag", "drag_and_drop":
            return [.perform([.drag(path: try fields.path(), button: .left, modifiers: try fields.modifiers())])]
        case "scroll", "scroll_at", "scroll_document":
            let (deltaX, deltaY) = try fields.scroll()
            let scroll = PointerAction.scroll(deltaX: deltaX, deltaY: deltaY, modifiers: try fields.modifiers())
            if kind == "scroll_document" {
                return [.perform([scroll.action(at: space.center)])]
            }
            return [try fields.optionalPoint().map { .perform([scroll.action(at: $0)]) } ?? .atPointer(scroll)]
        case "wait":
            return [.wait(try fields.duration(default: 1))]
        case "wait_5_seconds":
            return [.wait(.seconds(5))]
        case "cursor_position":
            return [.cursorPosition]
        case "screenshot", "take_screenshot":
            return [.screenshot(region: nil)]
        case "zoom":
            return [.screenshot(region: try fields.region())]
        default:
            throw ToolError("\"\(kind)\" is not a supported action.")
        }
    }

    static func keystroke(_ text: String) throws -> Keystroke {
        guard let keystroke = Keystroke(text) else {
            throw ToolError("\"\(text)\" is not a key combination, such as ctrl+c, Return or CTRL+ENTER.")
        }
        return keystroke
    }
}

// An action's parameters, in each vocabulary's spelling.
private struct Fields {
    let action: JSONValue
    let kind: String
    let space: CoordinateSpace
    let endSpace: CoordinateSpace

    func string(_ key: String) throws -> String {
        guard let value = action[key]?.stringValue, !value.isEmpty else { throw ToolError("\(kind) needs \(key).") }
        return value
    }

    func text() throws -> String {
        try string("text")
    }

    func strings(_ key: String) throws -> [String] {
        guard let values = action[key]?.arrayValue?.compactMap(\.stringValue), !values.isEmpty else {
            throw ToolError("\(kind) needs \(key) as a list of key names.")
        }
        return values
    }

    func bool(_ key: String, default value: Bool = false) -> Bool {
        action[key]?.boolValue ?? value
    }

    func repeatCount() throws -> Int {
        let count = action["repeat"]?.intValue ?? 1
        guard (1...InputVocabulary.maximumRepeat).contains(count) else {
            throw ToolError("repeat must be between 1 and \(InputVocabulary.maximumRepeat).")
        }
        return count
    }

    func duration(default seconds: Double) throws -> Duration {
        let value = action["duration"]?.numberValue ?? action["seconds"]?.numberValue ?? seconds
        guard value >= 0, value <= 300 else { throw ToolError("\(kind) lasts 0 to 300 seconds.") }
        return .milliseconds(Int64(value * 1000))
    }

    // A point as [x, y] in `coordinate`, or as `x` and `y`.
    func optionalPoint(in space: CoordinateSpace? = nil) throws -> DisplayPoint? {
        let space = space ?? self.space
        if let values = action["coordinate"]?.arrayValue {
            guard values.count == 2, let x = values[0].numberValue, let y = values[1].numberValue else {
                throw ToolError("\(kind) needs coordinate as [x, y].")
            }
            return try space.displayPoint(x: x, y: y)
        }
        guard let x = action["x"]?.numberValue, let y = action["y"]?.numberValue else { return nil }
        return try space.displayPoint(x: x, y: y)
    }

    func point(in space: CoordinateSpace? = nil) throws -> DisplayPoint {
        guard let point = try optionalPoint(in: space) else {
            throw ToolError("\(kind) needs coordinate as [x, y], or x and y.")
        }
        return point
    }

    func pair(_ x: String, _ y: String, in space: CoordinateSpace? = nil) throws -> DisplayPoint? {
        guard let x = action[x]?.numberValue, let y = action[y]?.numberValue else { return nil }
        return try (space ?? self.space).displayPoint(x: x, y: y)
    }

    // The end's points in the end display's space.
    func path() throws -> [DisplayPoint] {
        if let points = action["path"]?.arrayValue {
            let path = try points.enumerated().map { index, point in
                guard let x = point["x"]?.numberValue, let y = point["y"]?.numberValue else {
                    throw ToolError("\(kind) needs path as points {x, y}.")
                }
                return try (index == 0 ? space : endSpace).displayPoint(x: x, y: y)
            }
            guard path.count >= 2 else { throw ToolError("\(kind) needs at least two points in path.") }
            return path
        }
        if let start = action["start_coordinate"]?.arrayValue, start.count == 2,
            let x = start[0].numberValue, let y = start[1].numberValue
        {
            return [try space.displayPoint(x: x, y: y), try point(in: endSpace)]
        }
        if let start = try pair("start_x", "start_y"), let end = try pair("end_x", "end_y", in: endSpace) {
            return [start, end]
        }
        if let start = try pair("x", "y"), let end = try pair("destination_x", "destination_y", in: endSpace) {
            return [start, end]
        }
        throw ToolError("\(kind) needs start_coordinate and coordinate, a path, or start and end points.")
    }

    func button(for kind: String) throws -> MouseButton {
        switch kind {
        case "right_click": return .right
        case "middle_click": return .middle
        default:
            switch action["button"]?.stringValue ?? "left" {
            case "left": return .left
            case "right": return .right
            case "middle", "wheel": return .middle
            case "back": return .back
            case "forward": return .forward
            case let other: throw ToolError("\"\(other)\" is not a button: left, right, wheel, back or forward.")
            }
        }
    }

    // Held during a click, drag or scroll: `text` such as "shift" or "ctrl+shift", or `keys` such as ["CTRL"].
    func modifiers() throws -> Set<KeyModifier> {
        let names: [String]
        if let keys = action["keys"]?.arrayValue {
            names = keys.compactMap(\.stringValue)
        } else if let text = action["text"]?.stringValue {
            names = text.split(separator: "+").map(String.init)
        } else {
            return []
        }
        return Set(
            try names.map { name in
                guard let modifier = Key(name: name)?.modifier else {
                    throw ToolError("\"\(name)\" is not a modifier: shift, ctrl, alt or super.")
                }
                return modifier
            })
    }

    // In notches: wheel clicks, or pixels at 100 a notch.
    func scroll() throws -> (Double, Double) {
        if action["scroll_x"] != nil || action["scroll_y"] != nil {
            return (
                (action["scroll_x"]?.numberValue ?? 0) / InputAction.pixelsPerNotch,
                (action["scroll_y"]?.numberValue ?? 0) / InputAction.pixelsPerNotch
            )
        }
        let notches: Double
        if let amount = action["scroll_amount"]?.numberValue {
            notches = amount
        } else if let pixels = action["magnitude_in_pixels"]?.numberValue {
            notches = pixels / InputAction.pixelsPerNotch
        } else if let magnitude = action["magnitude"]?.numberValue {
            // The older Gemini models give it on the 0 to 999 grid.
            notches = magnitude / 1000 * Double(space.height) / InputAction.pixelsPerNotch
        } else {
            notches =
                kind == "scroll"
                ? InputVocabulary.defaultNotches
                : InputVocabulary.defaultMagnitude / InputAction.pixelsPerNotch
        }
        switch action["scroll_direction"]?.stringValue ?? action["direction"]?.stringValue {
        case "up": return (0, -notches)
        case "down": return (0, notches)
        case "left": return (-notches, 0)
        case "right": return (notches, 0)
        default: throw ToolError("\(kind) needs scroll_direction up, down, left or right, or scroll_x and scroll_y.")
        }
    }

    func region() throws -> DisplayRegion {
        guard let values = action["region"]?.arrayValue?.compactMap(\.numberValue),
            let corners = CoordinateSpace.Corners(values)
        else {
            throw ToolError("zoom needs region as [x0, y0, x1, y1].")
        }
        return try space.displayRegion(corners)
    }
}

extension InputStep {
    // The step's points on `display`, a drag's after its first on `end` (ADR-0226).
    func on(_ display: Int, end: Int) -> InputStep {
        guard case .perform(let actions) = self else { return self }
        return .perform(actions.map { $0.on(display, end: end) })
    }
}

extension InputAction {
    func on(_ display: Int, end: Int) -> InputAction {
        switch self {
        case .move(let point): .move(to: point.on(display))
        case .click(let point, let button, let count, let modifiers):
            .click(at: point.on(display), button: button, count: count, modifiers: modifiers)
        case .buttonDown(let button, let point): .buttonDown(button, at: point.on(display))
        case .buttonUp(let button, let point): .buttonUp(button, at: point.on(display))
        case .drag(let path, let button, let modifiers):
            .drag(
                path: path.enumerated().map { $0.element.on($0.offset == 0 ? display : end) }, button: button,
                modifiers: modifiers)
        case .scroll(let point, let deltaX, let deltaY, let modifiers):
            .scroll(at: point.on(display), deltaX: deltaX, deltaY: deltaY, modifiers: modifiers)
        case .press, .keyDown, .keyUp, .type, .keystrokes, .paste: self
        }
    }
}
