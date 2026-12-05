import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesVision

// The machine a control command acts on.
struct MachineArgument: ParsableArguments {
    @Argument(help: "The machine's identifier or name.")
    var machine: String
}

// A point on a display, in that display's guest pixels from its top-left corner (ADR-0226).
struct PointArguments: ParsableArguments {
    @Argument(help: "Horizontal position in guest pixels from the left edge.")
    var x: Int

    @Argument(help: "Vertical position in guest pixels from the top edge.")
    var y: Int

    @OptionGroup var display: DisplayOption

    var point: DisplayPoint {
        DisplayPoint(x: x, y: y, display: display.display)
    }
}

// Modifier keys held during a click, drag or scroll.
struct ModifierOptions: ParsableArguments {
    @Option(help: "Keys to hold, joined by +, such as shift or ctrl+alt.")
    var holding: String?

    func validate() throws {
        _ = try modifiers()
    }

    func modifiers() throws -> Set<KeyModifier> {
        guard let holding else { return [] }
        return Set(
            try holding.split(separator: "+").map { name in
                guard let modifier = Key(name: String(name))?.modifier else {
                    throw ValidationError("\"\(name)\" is not a modifier; use shift, ctrl, alt or cmd.")
                }
                return modifier
            })
    }
}

struct ButtonArgument: ExpressibleByArgument {
    var button: MouseButton

    init(_ button: MouseButton) {
        self.button = button
    }

    init?(argument: String) {
        guard let button = MouseButton(rawValue: argument.lowercased()) else { return nil }
        self.button = button
    }

    static var allValueStrings: [String] { MouseButton.allCases.map(\.rawValue) }

    var defaultValueDescription: String { button.rawValue }
}

// A frame id as vm screenshot prints it, such as 5e0c9b21-1287 (ADR-0108).
struct FrameArgument: ExpressibleByArgument {
    var frame: FrameID

    init?(argument: String) {
        guard let frame = FrameID(argument) else { return nil }
        self.frame = frame
    }
}

struct FrameOption: ParsableArguments {
    @Option(
        help: """
            The frame the coordinates come from, as vm screenshot prints it. The input is refused when the display has \
            shown another size, or the machine started again, since.
            """)
    var frame: FrameArgument?

    var id: FrameID? {
        frame?.frame
    }
}

// Displays count from 0; a Linux machine can have up to 4, and on Apple Virtualization that needs 3D acceleration
// (ADR-0188, ADR-0226).
struct DisplayOption: ParsableArguments {
    @Option(
        help: ArgumentHelp(
            "The display, from 0 to 3: a Linux machine can have up to 4, and on Apple Virtualization that needs 3D "
                + "acceleration."))
    var display = 0

    func validate() throws {
        guard DisplaySpec.indices.contains(display) else {
            throw ValidationError("--display is 0 to \(DisplaySpec.indices.upperBound - 1).")
        }
    }
}

// Performs `actions` on the machine named by `machine`, and says when the screen cannot be seen to check them
// (ADR-0071). With a frame, pointer actions keep to its epoch (ADR-0108).
func perform(_ actions: [InputAction], on machine: MachineArgument, frame: FrameID? = nil) async throws {
    let service = makeService()
    let id = try await runningMachine(machine.machine, in: service).id
    try await service.perform(actions, on: id, frame: frame)
    if let undrawn = try? await service.displayState(of: id).undrawn {
        printError("The input was sent; OSMates cannot see the screen to check it: \(undrawn)")
    }
}

extension VirtualMachineCommand {
    struct Resize: AsyncParsableCommand, JSONCommand, CommandExitStatuses {
        static let exitStatuses = [ExitStatus.checkFailed]

        static let configuration = CommandConfiguration(
            abstract: "Change the size of a machine's display, and a Windows or Linux machine's scale.",
            discussion: """
                A running Windows machine shows the new size within a second at a user's desktop or its lock screen; \
                at the login screen or a User Account Control prompt it waits for that desktop. Windows takes a new \
                scale on the user's desktop and draws at it from the next sign-in, so a scale set at the login screen \
                or on a stopped machine shows from the second. A Linux X11 desktop changes its mode, and the result \
                says when it keeps its own; GNOME, Plasma and Hyprland take the mode and the scale of the display, \
                and Xfce keeps one scale for every display; the displays beside it move with its new size. A Linux \
                console keeps its own mode inside the new size, with bars around it; a macOS machine keeps the scale \
                and density its window gave it. A stopped machine starts with the new display 0; a display after the \
                first takes the size of its window again at the next start.
                """)

        @Argument(help: "The machine's name or identifier.")
        var machine: String

        @Argument(
            help: """
                The size in pixels, such as 1920x1200; a width of a multiple of 8 for Linux and on the OSMates \
                engine, and an even height for Linux at scale 2.
                """)
        var size: DisplaySize

        @Option(help: "Windows and Linux: 1 or 2 pixels a point, 2 for 200%. Default: the machine's.")
        var scale: Int?

        @OptionGroup var display: DisplayOption

        @OptionGroup var output: OutputOptions<DisplayResizeResult>

        func run() async throws {
            let result = try await makeService().resizeDisplay(
                of: machine, display: display.display, width: size.spec.width, height: size.spec.height, scale: scale)
            if output.json {
                try output.printJSON(result)
            } else {
                print(result.verification)
            }
            if result.verification.status == .failed {
                throw CommandLineFailure.checkFailed(Explanation(problem: result.verification.evidence))
            }
        }
    }

    struct Screenshot: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Save a PNG image of a machine's display.")

        @OptionGroup var target: MachineArgument

        @OptionGroup var display: DisplayOption

        @Option(name: .shortAndLong, help: "The file to write. Default: <machine name>.png.")
        var output: String?

        func run() async throws {
            let service = makeService()
            let machine = try await runningMachine(target.machine, in: service)
            let screenshot = try await service.screenshot(of: machine.id, display: display.display)
            let url = URL(filePath: output ?? "\(machine.name).png")
            try screenshot.png.write(to: url)
            let shown = screenshot.display.map { "display \($0) of \(machine.name)" } ?? machine.name
            print(
                "Saved \(screenshot.width) x \(screenshot.height) screenshot of \(shown)"
                    + (screenshot.frame.map { ", frame \($0)," } ?? "") + " to \(url.path).")
        }
    }

    struct Text: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print the text on a machine's screen, each line with its box in display pixels.")

        @OptionGroup var target: MachineArgument

        @OptionGroup var display: DisplayOption

        @OptionGroup var output: OutputOptions<[ScreenText]>

        func run() async throws {
            let service = makeService()
            let machine = try await runningMachine(target.machine, in: service)
            let shot = try await service.screenshot(of: machine.id, display: display.display)
            let lines = try await VisionTextRecognizer().recognizeText(in: shot.png)
            if output.json {
                try output.printJSON(lines)
                return
            }
            for line in lines {
                print("\(line.x),\(line.y) \(line.width)x\(line.height)  \(line.text)")
            }
        }
    }

    struct Wait: AsyncParsableCommand, CommandExitStatuses {
        static let exitStatuses = [ExitStatus.checkFailed]

        static let configuration = CommandConfiguration(
            abstract: "Wait until a machine's screen changes, or until it is still.",
            discussion: "Prints the frame it ended at, and fails when the time ran out first.")

        enum Until: String, ExpressibleByArgument, CaseIterable {
            case changed, stable
        }

        @OptionGroup var target: MachineArgument

        @OptionGroup var display: DisplayOption

        @Option(help: "changed or stable.")
        var until = Until.changed

        @Option(
            help: "For changed: a frame id, as vm screenshot prints it. Default: the frame when the command starts.")
        var since: FrameArgument?

        @Option(help: "For stable: milliseconds without a new frame.")
        var quiet = 500

        @Option(help: "Seconds to wait at most.")
        var timeout = 30

        func run() async throws {
            let service = makeService()
            let machine = try await runningMachine(target.machine, in: service)
            let condition: DisplayCondition
            switch until {
            case .changed:
                if let since {
                    condition = .changed(since: since.frame)
                } else {
                    let shown = try await service.displayState(of: machine.id, display: display.display)
                    condition = .changed(since: shown.frame)
                }
            case .stable:
                condition = .stable(quiet: .milliseconds(quiet))
            }
            let wait = try await service.waitForDisplay(
                of: machine.id, display: display.display, until: condition, timeout: .seconds(timeout))
            print("Frame \(wait.state.frame).")
            if let undrawn = wait.state.undrawn, !wait.isSatisfied {
                printError("OSMates cannot see the screen: \(undrawn)")
            }
            if !wait.isSatisfied {
                throw CommandLineFailure.checkFailed(
                    Explanation(problem: "The display was not \(until.rawValue) within \(timeout) seconds."))
            }
        }
    }

    struct TypeText: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "type",
            abstract: "Type text on the machine's keyboard, or paste it through the guest's clipboard.",
            discussion: """
                auto, the default, types what fits within 30 seconds and pastes what the guest's layout can't type. \
                keys types on the guest's layout at about 40 characters a second. paste puts the text on the guest's \
                clipboard and presses the paste shortcut, which works with any layout and character.

                keys refuses text it can't type before that part goes in. Parts typed before it stay typed.

                Keyboard layouts in a machine: https://osmates.com/docs/keyboard

                Examples:
                $ osmates vm type dev 'hello world'
                $ osmates vm type dev --method paste 'Grüße aus Köln\\n'
                """)

        enum Method: String, ExpressibleByArgument, CaseIterable {
            case auto, keys, paste
        }

        @OptionGroup var target: MachineArgument

        @Argument(help: "The text to type. \\n types Return.")
        var text: String

        @Option(
            help: ArgumentHelp(
                "How the text goes in.",
                discussion: """
                    A Windows or macOS guest's agent tells keys its layout, and a machine set up with US or ABC whose \
                    agent can't tell types on US. A Linux guest types only on the us layout. keys refuses a character \
                    the layout lacks or types only through a dead key, such as ê on French. It also refuses text under \
                    a macOS input method, and at a macOS login window set up with another layout. Printable ASCII \
                    types as its dead key and Space where it needs one.
                    """))
        var method = Method.auto

        // keys sends one request a part, so Control-C stops it after the part in flight. A part the guest's layout
        // takes longer to type than the estimate goes again in two; nothing of a refused part was typed.
        func run() async throws {
            let text = text.replacingOccurrences(of: "\\n", with: "\n")
            switch method {
            case .auto:
                do {
                    try await perform([InputAction.typedOrPasted(text)], on: target)
                } catch ServiceError.notTypeable {
                    try await perform([.paste(text)], on: target)
                }
            case .keys:
                let service = makeService()
                let machine = try await runningMachine(target.machine, in: service)
                var parts = InputAction.typingParts(of: text)
                while !parts.isEmpty {
                    let part = parts.removeFirst()
                    do {
                        try await service.perform([.type(part)], on: machine.id)
                    } catch ServiceError.notTypeable(.tooLong, _) where part.count > 1 {
                        parts.insert(contentsOf: InputAction.halves(of: part), at: 0)
                    }
                }
            case .paste:
                try await perform([.paste(text)], on: target)
            }
        }
    }

    struct Key: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Press keys, such as return, shift+a, ctrl+c, cmd+space or CTRL+ENTER.",
            discussion: """
                Keys go as named, whatever keyboard shortcuts the machine's window uses for a person. Keys a US \
                keyboard lacks take their W3C names: intl-backslash (next to left Shift on ISO keyboards), intl-ro, \
                intl-yen, keypad-comma, lang1 (かな, IME on), lang2 (英数, IME off), kana-mode, convert and \
                non-convert. Machines on Apple Virtualization have only the keys of Apple's keyboards.
                """)

        @OptionGroup var target: MachineArgument

        @Argument(
            help: "Keys to press in order, each a key with optional modifiers joined by +.",
            transform: VirtualMachineCommand.Key.keystroke)
        var keys: [Keystroke]

        @Option(help: "Times to press them.")
        var repeating = 1

        static func keystroke(_ text: String) throws -> Keystroke {
            guard let keystroke = Keystroke(text) else { throw ValidationError("\"\(text)\" is not a key.") }
            return keystroke
        }

        func run() async throws {
            let keystrokes = keys.map(InputAction.press)
            try await perform(Array(repeating: keystrokes, count: max(1, repeating)).flatMap { $0 }, on: target)
        }
    }

    struct Move: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Move the pointer.")

        @OptionGroup var target: MachineArgument
        @OptionGroup var position: PointArguments
        @OptionGroup var frame: FrameOption

        func run() async throws {
            try await perform([.move(to: position.point)], on: target, frame: frame.id)
        }
    }

    struct Click: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Click at a point.")

        @OptionGroup var target: MachineArgument
        @OptionGroup var position: PointArguments
        @OptionGroup var modifiers: ModifierOptions
        @OptionGroup var frame: FrameOption

        @Option(help: "left, right, middle, back or forward.")
        var button = ButtonArgument(.left)

        @Option(help: "Clicks in a row: 2 for a double click.")
        var count = 1

        func run() async throws {
            try await perform(
                [.click(at: position.point, button: button.button, count: count, modifiers: try modifiers.modifiers())],
                on: target, frame: frame.id)
        }
    }

    struct Drag: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Drag through points.")

        @OptionGroup var target: MachineArgument
        @OptionGroup var modifiers: ModifierOptions
        @OptionGroup var frame: FrameOption

        @Argument(help: "Points to drag through: x1 y1 x2 y2 and so on, in guest pixels.")
        var coordinates: [Int]

        @Option(help: "left, right, middle, back or forward.")
        var button = ButtonArgument(.left)

        @OptionGroup var display: DisplayOption

        @Option(help: "The display the points after the first are on, from 0 to 3. Default: --display.")
        var toDisplay: Int?

        func validate() throws {
            guard coordinates.count >= 4, coordinates.count.isMultiple(of: 2) else {
                throw ValidationError("Give at least two points: x1 y1 x2 y2.")
            }
            if let toDisplay, !DisplaySpec.indices.contains(toDisplay) {
                throw ValidationError("--to-display is 0 to \(DisplaySpec.indices.upperBound - 1).")
            }
        }

        func run() async throws {
            let path = stride(from: 0, to: coordinates.count, by: 2).map {
                DisplayPoint(
                    x: coordinates[$0], y: coordinates[$0 + 1],
                    display: $0 == 0 ? display.display : toDisplay ?? display.display)
            }
            try await perform(
                [.drag(path: path, button: button.button, modifiers: try modifiers.modifiers())], on: target,
                frame: frame.id)
        }
    }

    struct Scroll: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Turn the scroll wheel at a point.")

        @OptionGroup var target: MachineArgument
        @OptionGroup var position: PointArguments
        @OptionGroup var modifiers: ModifierOptions
        @OptionGroup var frame: FrameOption

        @Option(
            name: .customLong("dy"), parsing: .unconditional,
            help: "Notches to scroll down, parts of one included; negative scrolls up.")
        var deltaY = 0.0

        @Option(
            name: .customLong("dx"), parsing: .unconditional,
            help: "Notches to scroll right, parts of one included; negative scrolls left.")
        var deltaX = 0.0

        func run() async throws {
            try await perform(
                [.scroll(at: position.point, deltaX: deltaX, deltaY: deltaY, modifiers: try modifiers.modifiers())],
                on: target, frame: frame.id)
        }
    }
}
