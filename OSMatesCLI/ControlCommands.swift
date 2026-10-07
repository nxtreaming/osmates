import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesDomain

/// The machine a control command acts on.
struct MachineArgument: ParsableArguments {
    @Argument(help: "The machine's identifier or name.")
    var machine: String
}

/// A point on the display, in guest pixels from the top-left corner.
struct PointArguments: ParsableArguments {
    @Argument(help: "Horizontal position in guest pixels from the left edge.")
    var x: Int

    @Argument(help: "Vertical position in guest pixels from the top edge.")
    var y: Int

    var point: DisplayPoint {
        DisplayPoint(x: x, y: y)
    }
}

/// Reads a `--button` option.
func mouseButton(_ text: String) throws -> MouseButton {
    guard let button = MouseButton(rawValue: text.lowercased()) else {
        throw ValidationError("\"\(text)\" is not a button; use left, right or middle.")
    }
    return button
}

/// Performs `actions` on the machine named by `machine`.
func perform(_ actions: [InputAction], on machine: MachineArgument) async throws {
    let service = makeService()
    try await service.perform(actions, on: try await runningMachine(machine.machine, in: service).id)
}

extension VirtualMachineCommand {
    struct Screenshot: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Save a PNG image of a machine's display.")

        @OptionGroup var target: MachineArgument

        @Option(name: .shortAndLong, help: "The file to write; defaults to <machine name>.png.")
        var output: String?

        func run() async throws {
            let service = makeService()
            let machine = try await runningMachine(target.machine, in: service)
            let screenshot = try await service.screenshot(of: machine.id)
            let url = URL(filePath: output ?? "\(machine.name).png")
            try screenshot.png.write(to: url)
            print("Saved \(screenshot.width) x \(screenshot.height) screenshot of \(machine.name) to \(url.path).")
        }
    }

    struct TypeText: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "type", abstract: "Type text on the machine's keyboard, with a US layout.")

        @OptionGroup var target: MachineArgument

        @Argument(help: "The text to type. \\n types Return.")
        var text: String

        func run() async throws {
            try await perform([.type(text.replacingOccurrences(of: "\\n", with: "\n"))], on: target)
        }
    }

    struct Key: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Press keys, such as return, shift+a, ctrl+c or cmd+space.")

        @OptionGroup var target: MachineArgument

        @Argument(help: "Keys to press in order, each a key with optional modifiers joined by +.")
        var keys: [String]

        func run() async throws {
            let keystrokes = try keys.map { text in
                guard let keystroke = Keystroke(text) else { throw ValidationError("\"\(text)\" is not a key.") }
                return InputAction.press(keystroke)
            }
            try await perform(keystrokes, on: target)
        }
    }

    struct Move: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Move the pointer.")

        @OptionGroup var target: MachineArgument
        @OptionGroup var position: PointArguments

        func run() async throws {
            try await perform([.move(to: position.point)], on: target)
        }
    }

    struct Click: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Click at a point.")

        @OptionGroup var target: MachineArgument
        @OptionGroup var position: PointArguments

        @Option(help: "left, right or middle.", transform: mouseButton)
        var button = MouseButton.left

        @Option(help: "Clicks in a row: 2 for a double click.")
        var count = 1

        func run() async throws {
            try await perform([.click(at: position.point, button: button, count: count)], on: target)
        }
    }

    struct Drag: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Drag from one point to another.")

        @OptionGroup var target: MachineArgument

        @Argument(help: "Start and end points: x1 y1 x2 y2, in guest pixels.")
        var coordinates: [Int]

        @Option(help: "left, right or middle.", transform: mouseButton)
        var button = MouseButton.left

        func validate() throws {
            guard coordinates.count == 4 else { throw ValidationError("Give four coordinates: x1 y1 x2 y2.") }
        }

        func run() async throws {
            let start = DisplayPoint(x: coordinates[0], y: coordinates[1])
            let end = DisplayPoint(x: coordinates[2], y: coordinates[3])
            try await perform([.drag(from: start, to: end, button: button)], on: target)
        }
    }

    struct Scroll: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Turn the scroll wheel at a point.")

        @OptionGroup var target: MachineArgument
        @OptionGroup var position: PointArguments

        @Option(name: .customLong("dy"), parsing: .unconditional, help: "Notches to scroll down; negative scrolls up.")
        var deltaY = 0

        @Option(
            name: .customLong("dx"), parsing: .unconditional, help: "Notches to scroll right; negative scrolls left.")
        var deltaX = 0

        func run() async throws {
            try await perform([.scroll(at: position.point, deltaX: deltaX, deltaY: deltaY)], on: target)
        }
    }
}
