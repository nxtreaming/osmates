import ArgumentParser
import Foundation
import OSMatesClients
import OSMatesDomain
import OSMatesMCP

// The screen's and input's commands of `osmates agent`, one for each computer-use operation, each on one tool; the
// values go to AgentCommandLine, which builds the tool's arguments (ADR-0143).
enum AgentScreenCommands {
    static let commands: [any AgentToolCommand.Type] = [
        AgentScreenshot.self, AgentWait.self, AgentReadText.self, AgentElements.self, AgentAct.self, AgentClick.self,
        AgentMove.self, AgentDrag.self, AgentScroll.self, AgentKey.self, AgentActions.self, AgentType.self,
        AgentClipboard.Read.self, AgentClipboard.Write.self, AgentResize.self, AgentSignIn.self,
    ]

    // The words after `osmates agent` that run a tool; input_actions has its batch here, and one command per action.
    static func command(of tool: String) -> String? {
        switch tool {
        case "input_actions": "actions"
        case "vm_read_clipboard": "clipboard read"
        case "vm_write_clipboard": "clipboard write"
        default: commands.first { $0.tool == tool }?._commandName
        }
    }
}

struct AgentMachine: ParsableArguments {
    @Argument(help: "The machine's name or identifier, as vm_list shows it.")
    var machine: String
}

struct AgentCoordinates: ParsableArguments {
    @Option(help: "display, screenshot or normalized_1000. Default: display.")
    var coordinateSpace: String?

    @Option(help: "With --coordinate-space screenshot: the width of the screenshot the coordinates are in.")
    var screenshotWidth: Int?

    var value: AgentCommandLine.Coordinates {
        AgentCommandLine.Coordinates(space: coordinateSpace, screenshotWidth: screenshotWidth)
    }
}

struct AgentImage: ParsableArguments {
    @Option(help: "The longest side of the image in pixels. Default: 1280.")
    var maxLongEdge: Int?

    @Option(help: "jpeg or png.")
    var format: String?

    var value: AgentCommandLine.Image {
        AgentCommandLine.Image(maxLongEdge: maxLongEdge, format: format)
    }
}

struct AgentInput: ParsableArguments {
    @Option(
        name: .customLong("frame-id"),
        help: "The frameId of the screenshot the coordinates come from; refused once the display shows another size.")
    var frameID: String?

    @OptionGroup var coordinates: AgentCoordinates

    @Flag(help: "Take a screenshot after the input.")
    var screenshotAfter = false

    @OptionGroup var image: AgentImage

    @Option(
        help: """
            The display the points, --frame-id and --screenshot-after are of, counted from 0. Default: 0. Displays \
            after 0 take the pointer once the guest agent reports the desktop's layout.
            """)
    var display: Int?

    var value: AgentCommandLine.Input {
        AgentCommandLine.Input(
            frameID: frameID, coordinates: coordinates.value, screenshotAfter: screenshotAfter, image: image.value,
            display: display)
    }
}

struct AgentPoint: ParsableArguments {
    @Argument(help: "Horizontal position from the left edge, in the coordinate space.")
    var x: Int

    @Argument(help: "Vertical position from the top edge, in the coordinate space.")
    var y: Int
}

struct AgentHolding: ParsableArguments {
    @Option(help: "Keys to hold, joined by +, such as shift or ctrl+alt.")
    var holding: String?
}

// Displays count from 0 (ADR-0188).
struct AgentDisplay: ParsableArguments {
    @Option(
        help: ArgumentHelp(
            "The display, counted from 0. Default: 0. A Linux machine can have up to 4, and on Apple Virtualization "
                + "that needs 3D acceleration."))
    var display: Int?
}

struct AgentScreenshot: AgentToolCommand {
    static let configuration = CommandConfiguration(
        commandName: "screenshot",
        abstract: "Take a screenshot, or zoom into a region; standard error names the image.")
    static let tool: String? = "screen_capture"

    @OptionGroup var target: AgentMachine

    @Option(parsing: .upToNextOption, help: "x0 y0 x1 y1: the region to zoom into, in the coordinate space.")
    var region: [Double] = []

    @OptionGroup var display: AgentDisplay
    @OptionGroup var coordinates: AgentCoordinates
    @OptionGroup var image: AgentImage
    @OptionGroup var output: AgentOutput

    func toolCall() throws -> (tool: String, arguments: [String: JSONValue]) {
        (
            "screen_capture",
            try AgentCommandLine.screenshot(
                target.machine, region: region, coordinates: coordinates.value, image: image.value,
                display: display.display)
        )
    }
}

struct AgentWait: AgentToolCommand {
    static let configuration = CommandConfiguration(
        commandName: "wait", abstract: "Wait until the screen changes, or until it is still.")
    static let tool: String? = "screen_wait"

    @OptionGroup var target: AgentMachine

    @Option(help: "changed or stable. Default: changed.")
    var until: String?

    @Option(help: "A frameId from an earlier result, to wait for a change since.")
    var sinceFrame: String?

    @Option(help: "With --until stable: milliseconds without a new frame. Default: 500.")
    var quietMs: Int?

    @Option(help: "Seconds to wait at most. Default: 10.")
    var timeoutSeconds: Int?

    @Flag(help: "Take a screenshot once the wait ends.")
    var screenshot = false

    @OptionGroup var display: AgentDisplay
    @OptionGroup var image: AgentImage
    @OptionGroup var output: AgentOutput

    func toolCall() throws -> (tool: String, arguments: [String: JSONValue]) {
        (
            "screen_wait",
            AgentCommandLine.wait(
                target.machine, until: until, sinceFrame: sinceFrame, quietMS: quietMs,
                timeoutSeconds: timeoutSeconds, screenshot: screenshot, image: image.value, display: display.display)
        )
    }
}

struct AgentReadText: AgentToolCommand {
    static let configuration = CommandConfiguration(
        commandName: "text", abstract: "Read the text on the screen, with a box for each line.")
    static let tool: String? = "screen_text"

    @OptionGroup var target: AgentMachine

    @Option(parsing: .upToNextOption, help: "x0 y0 x1 y1: read only within this region, in the coordinate space.")
    var region: [Double] = []

    @OptionGroup var coordinates: AgentCoordinates

    @Option(help: "The lowest confidence to keep, from 0 to 1. Default: 0.3.")
    var minConfidence: Double?

    @OptionGroup var display: AgentDisplay
    @OptionGroup var output: AgentOutput

    func toolCall() throws -> (tool: String, arguments: [String: JSONValue]) {
        (
            "screen_text",
            try AgentCommandLine.text(
                target.machine, region: region, coordinates: coordinates.value, minConfidence: minConfidence,
                display: display.display)
        )
    }
}

struct AgentElements: AgentToolCommand {
    static let configuration = CommandConfiguration(
        commandName: "elements",
        abstract: "List the controls on the screen, with refs and boxes, in Windows, macOS and a Linux desktop."
    )
    static let tool: String? = "screen_elements"

    @OptionGroup var target: AgentMachine

    @Option(help: "focused, screen or element. Default: focused.")
    var scope: String?

    @Option(help: "With --scope element: the ref whose subtree to read.")
    var ref: String?

    @Option(help: "Levels to read. Default: 30, or 3 with --mode skeleton, which reads 99 at most.")
    var maxDepth: Int?

    @Option(help: "Elements to read at most, also unlisted ones. Default: 500.")
    var maxElements: Int?

    @Flag(help: "List elements scrolled or collapsed out of view.")
    var includeOffscreen = false

    @Option(
        help: """
            full, interactive or skeleton. Default: full. interactive reads windows, the focused element and those \
            that take an action other than focus and scroll_into_view. skeleton reads the first levels, each element \
            with its count of children.
            """)
    var mode: String?

    @Option(
        help: """
            A readId this session got: list only what was added, removed or changed since that read, read again \
            with its scope, mode and limits.
            """)
    var since: String?

    @OptionGroup var coordinates: AgentCoordinates

    @Option(help: "Seconds the guest takes at most. Default: 5.")
    var timeoutSeconds: Int?

    @OptionGroup var output: AgentOutput

    func toolCall() throws -> (tool: String, arguments: [String: JSONValue]) {
        (
            "screen_elements",
            AgentCommandLine.elements(
                target.machine, scope: scope, ref: ref, maxDepth: maxDepth, maxElements: maxElements,
                includeOffscreen: includeOffscreen, mode: mode, since: since, coordinates: coordinates.value,
                timeoutSeconds: timeoutSeconds)
        )
    }
}

struct AgentAct: AgentToolCommand {
    static let configuration = CommandConfiguration(
        commandName: "act", abstract: "Act on a control by the ref elements gave it.")
    static let tool: String? = "element_action"

    @OptionGroup var target: AgentMachine

    @Argument(help: "A ref from osmates agent elements.")
    var ref: String

    @Argument(help: "invoke, toggle, expand, collapse, select, set_value, focus or scroll_into_view.")
    var action: String

    @Option(help: "For set_value: the text, or the number.")
    var value: String?

    @OptionGroup var coordinates: AgentCoordinates

    @Option(help: "Seconds the guest takes at most. Default: 5.")
    var timeoutSeconds: Int?

    @OptionGroup var output: AgentOutput

    func toolCall() throws -> (tool: String, arguments: [String: JSONValue]) {
        (
            "element_action",
            AgentCommandLine.act(
                target.machine, ref: ref, action: action, value: value, coordinates: coordinates.value,
                timeoutSeconds: timeoutSeconds)
        )
    }
}

struct AgentClick: AgentToolCommand {
    static let configuration = CommandConfiguration(commandName: "click", abstract: "Click at a point.")
    static let tool: String? = "input_actions"

    @OptionGroup var target: AgentMachine
    @OptionGroup var position: AgentPoint

    @Option(help: "left, right, middle, back or forward. Default: left.")
    var button: String?

    @Option(help: "Clicks in a row: 2 for a double click, 3 for a triple click.")
    var count = 1

    @OptionGroup var holding: AgentHolding
    @OptionGroup var input: AgentInput
    @OptionGroup var output: AgentOutput

    func toolCall() throws -> (tool: String, arguments: [String: JSONValue]) {
        (
            "input_actions",
            try AgentCommandLine.click(
                target.machine, x: position.x, y: position.y, button: button, count: count, holding: holding.holding,
                input: input.value)
        )
    }
}

struct AgentMove: AgentToolCommand {
    static let configuration = CommandConfiguration(commandName: "move", abstract: "Move the pointer.")
    static let tool: String? = "input_actions"

    @OptionGroup var target: AgentMachine
    @OptionGroup var position: AgentPoint
    @OptionGroup var holding: AgentHolding
    @OptionGroup var input: AgentInput
    @OptionGroup var output: AgentOutput

    func toolCall() throws -> (tool: String, arguments: [String: JSONValue]) {
        (
            "input_actions",
            AgentCommandLine.move(
                target.machine, x: position.x, y: position.y, holding: holding.holding, input: input.value)
        )
    }
}

struct AgentDrag: AgentToolCommand {
    static let configuration = CommandConfiguration(commandName: "drag", abstract: "Drag through points.")
    static let tool: String? = "input_actions"

    @OptionGroup var target: AgentMachine

    @Argument(help: "Points to drag through: x1 y1 x2 y2 and so on, in the coordinate space.")
    var points: [Int]

    @Option(help: "The display the points after the first are on, counted from 0. Default: --display.")
    var toDisplay: Int?

    @OptionGroup var holding: AgentHolding
    @OptionGroup var input: AgentInput
    @OptionGroup var output: AgentOutput

    func toolCall() throws -> (tool: String, arguments: [String: JSONValue]) {
        (
            "input_actions",
            try AgentCommandLine.drag(
                target.machine, points: points, holding: holding.holding, toDisplay: toDisplay, input: input.value)
        )
    }
}

struct AgentScroll: AgentToolCommand {
    static let configuration = CommandConfiguration(
        commandName: "scroll", abstract: "Turn the scroll wheel at a point.")
    static let tool: String? = "input_actions"

    @OptionGroup var target: AgentMachine
    @OptionGroup var position: AgentPoint

    @Option(
        name: .customLong("dx"), parsing: .unconditional,
        help: "Notches to scroll right, parts of one included; negative scrolls left.")
    var deltaX = 0.0

    @Option(
        name: .customLong("dy"), parsing: .unconditional,
        help: "Notches to scroll down, parts of one included; negative scrolls up.")
    var deltaY = 0.0

    @OptionGroup var holding: AgentHolding
    @OptionGroup var input: AgentInput
    @OptionGroup var output: AgentOutput

    func toolCall() throws -> (tool: String, arguments: [String: JSONValue]) {
        (
            "input_actions",
            AgentCommandLine.scroll(
                target.machine, x: position.x, y: position.y, dx: deltaX, dy: deltaY, holding: holding.holding,
                input: input.value)
        )
    }
}

struct AgentKey: AgentToolCommand {
    static let configuration = CommandConfiguration(
        commandName: "key", abstract: "Press keys, such as return, shift+a, ctrl+c or cmd+space.")
    static let tool: String? = "input_actions"

    @OptionGroup var target: AgentMachine

    @Argument(help: "Keys to press in order, each a key with optional modifiers joined by +.")
    var keys: [String]

    @Option(help: "Times to press them.")
    var repeating = 1

    @OptionGroup var input: AgentInput
    @OptionGroup var output: AgentOutput

    func toolCall() throws -> (tool: String, arguments: [String: JSONValue]) {
        (
            "input_actions",
            try AgentCommandLine.key(target.machine, keys: keys, repeating: repeating, input: input.value)
        )
    }
}

struct AgentActions: AgentToolCommand {
    static let configuration = CommandConfiguration(
        commandName: "actions",
        abstract: "Send a batch of input actions, as input_actions takes them.",
        discussion: """
            The actions are input_actions' whole vocabulary as one JSON array; - reads it from standard input. \
            `osmates agent tools input_actions` describes them. The batch stops at the first action that fails.
            """)
    static let tool: String? = "input_actions"

    @OptionGroup var target: AgentMachine

    @Argument(help: "The actions as one JSON array, or - to read it from standard input.", transform: readList)
    var actions: [JSONValue]

    @OptionGroup var input: AgentInput
    @OptionGroup var output: AgentOutput

    func toolCall() throws -> (tool: String, arguments: [String: JSONValue]) {
        ("input_actions", AgentCommandLine.actions(target.machine, actions, input: input.value))
    }

    @Sendable static func readList(_ text: String) throws -> [JSONValue] {
        try AgentCommandLine.list(text == "-" ? standardInput() : text)
    }
}

struct AgentType: AgentToolCommand {
    static let configuration = CommandConfiguration(
        commandName: "type", abstract: "Type text, as keystrokes or through the guest's clipboard.")
    static let tool: String? = "type_text"

    @OptionGroup var target: AgentMachine

    @Argument(help: "The text.")
    var text: String

    @Option(help: "auto, keys or paste. Default: auto.")
    var method: String?

    @Flag(help: "Press Return after the text.")
    var submit = false

    @OptionGroup var output: AgentOutput

    func toolCall() throws -> (tool: String, arguments: [String: JSONValue]) {
        ("type_text", AgentCommandLine.type(target.machine, text: text, method: method, submit: submit))
    }
}

struct AgentClipboard: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "clipboard", abstract: "Read or write a machine's clipboard.",
        subcommands: [Read.self, Write.self])

    struct Read: AgentToolCommand {
        static let configuration = CommandConfiguration(
            commandName: "read", abstract: "Read the clipboard; standard error names an image it holds.")
        static let tool: String? = "vm_read_clipboard"

        @OptionGroup var target: AgentMachine

        @Option(help: "text, image or files. Default: all it holds.")
        var part: String?

        @OptionGroup var image: AgentImage
        @OptionGroup var output: AgentOutput

        func toolCall() throws -> (tool: String, arguments: [String: JSONValue]) {
            ("vm_read_clipboard", AgentCommandLine.readClipboard(target.machine, part: part, image: image.value))
        }
    }

    struct Write: AgentToolCommand {
        static let configuration = CommandConfiguration(
            commandName: "write", abstract: "Put text, an image or both on the clipboard.")
        static let tool: String? = "vm_write_clipboard"

        @OptionGroup var target: AgentMachine

        @Option(help: "The text to put there.")
        var text: String?

        @Option(help: "A PNG image, in base64.")
        var image: String?

        @OptionGroup var output: AgentOutput

        func toolCall() throws -> (tool: String, arguments: [String: JSONValue]) {
            ("vm_write_clipboard", try AgentCommandLine.writeClipboard(target.machine, text: text, image: image))
        }
    }
}

struct AgentResize: AgentToolCommand, CommandExitStatuses {
    static let configuration = CommandConfiguration(
        commandName: "resize", abstract: "Change the display's size; take a new screenshot after.")
    static let tool: String? = "vm_resize"
    static let exitStatuses: [ExitStatus] = [.checkFailed]

    @OptionGroup var target: AgentMachine

    @Argument(help: "The size as WxH, such as 1920x1080.")
    var size: String

    @Option(help: "Windows and Linux: 1 or 2 pixels a point, 2 for 200%. Default: the machine's.")
    var scale: Int?

    @OptionGroup var output: AgentOutput

    func toolCall() throws -> (tool: String, arguments: [String: JSONValue]) {
        ("vm_resize", try AgentCommandLine.resize(target.machine, size: size, scale: scale))
    }
}

struct AgentSignIn: AgentToolCommand, CommandExitStatuses {
    static let configuration = CommandConfiguration(
        commandName: "sign-in", abstract: "Sign in to the machine's desktop with its password.")
    static let tool: String? = "vm_sign_in"
    static let exitStatuses: [ExitStatus] = [.checkFailed]

    @OptionGroup var target: AgentMachine

    @Flag(help: "The screen shows the lock screen, for a guest that cannot tell.")
    var locked = false

    @OptionGroup var output: AgentOutput

    func toolCall() throws -> (tool: String, arguments: [String: JSONValue]) {
        ("vm_sign_in", AgentCommandLine.signIn(target.machine, locked: locked))
    }
}
