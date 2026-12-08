import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP

// The controls of a machine's windows, through UI Automation in Windows, AX in macOS and AT-SPI on a Linux desktop, and
// actions on them by ref (ADR-0058, ADR-0081, ADR-0146).
extension VirtualMachineCommand {
    struct Elements: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract:
                "Print the controls of a Windows, macOS or Linux desktop machine, each with its ref and box in display "
                + "pixels.",
            discussion: """
                Each line is an element, indented by depth: its role, name, value, ref, box [x0, y0, x1, y1], states \
                and actions. Refs are new at every read; act on them with `osmates vm act`. --mode interactive lists \
                what takes an action, --mode skeleton 3 levels with each element's count of children, whose refs \
                read further with --ref, and --since a read id lists only what changed since that read: + added, ~ \
                changed, - removed. The guest's text is printed with its control characters escaped. Windows reads \
                them through UI Automation, macOS through AX once a person at the machine allows OSMates Agent in its \
                Privacy & Security settings, which clones of the machine keep, and a Linux desktop through AT-SPI, \
                without boxes in GTK 4 apps or on a Wayland desktop other than Hyprland, KDE Plasma 6 or the GNOME of \
                image ubuntu-26.04-desktop.
                """)

        enum Scope: String, ExpressibleByArgument, CaseIterable {
            case focused, screen
        }

        enum Mode: String, ExpressibleByArgument, CaseIterable {
            case full, interactive, skeleton
        }

        @OptionGroup var target: MachineArgument

        @Option(
            help: """
                focused for the window with the focus and its menus and popups, or screen for every window. Default: \
                focused.
                """)
        var scope: Scope?

        @Option(help: "Read the subtree of this ref instead.")
        var ref: String?

        @Option(help: "Levels to read, 1 to 100. Default: 30, or 3 with --mode skeleton, which reads 99 at most.")
        var depth: Int?

        @Option(help: "Elements to read at most, also those not listed, 1 to 2000. Default: 500.")
        var elements: Int?

        @Flag(help: "Also list elements scrolled or collapsed out of view.")
        var offscreen = false

        @Option(
            help: """
                full, interactive or skeleton. Default: full. interactive reads windows, the focused element and those \
                that take an action other than focus and scroll-into-view. skeleton reads the first levels, each \
                element with its count of children.
                """)
        var mode: Mode?

        @Option(
            help: """
                A read id: list only what was added, removed or changed since that read, read again with its scope, \
                mode and limits.
                """)
        var since: String?

        @Option(help: "Seconds the guest may take, 1 to 20.")
        var timeout = 5

        @OptionGroup var output: OutputOptions<AccessibilityRead>

        var request: AccessibilityReadRequest {
            get throws {
                try AccessibilityReadRequest.make(
                    scope: ref == nil ? scope.map { $0 == .screen ? .screen : .focused } : .element, ref: ref,
                    depth: depth, elements: elements, offscreen: offscreen ? true : nil,
                    mode: mode.flatMap { AccessibilityReadMode(rawValue: $0.rawValue) }, since: since,
                    timeout: .seconds(timeout))
            }
        }

        func validate() throws {
            guard (1...20).contains(timeout) else { throw ValidationError("--timeout is 1 to 20 seconds.") }
            do {
                _ = try request
            } catch {
                throw ValidationError(String(describing: error))
            }
        }

        func run() async throws {
            let service = makeService()
            let machine = try await runningMachine(target.machine, in: service)
            let read = try await service.accessibilityRead(try request, of: machine.id)
            if output.json {
                try output.printJSON(read)
                return
            }
            let outline = AccessibilityOutline.command
            print("\(machine.name), \(outline.summary(of: read)), boxes in display pixels:")
            for line in outline.lines(of: read) {
                print(line)
            }
        }
    }

    struct Act: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract:
                "Act on a control of a Windows, macOS or Linux desktop machine by the ref `osmates vm elements` "
                + "printed.",
            discussion: """
                invoke presses a button or a menu item, or else toggles, selects or expands it; set-value takes the \
                value, or - to read it from standard input. It sends no keys or clicks, and prints whether the effect \
                was verified.
                """)

        @OptionGroup var target: MachineArgument

        @Argument(help: "A ref, such as kqzxw41.")
        var ref: String

        @Argument(help: "What to do.")
        var action: ElementActionArgument

        @Argument(help: "For set-value: the text or number, or - for standard input.")
        var value: String?

        @Option(help: "Seconds the guest may take, 1 to 20.")
        var timeout = 5

        @OptionGroup var output: OutputOptions<ElementActionOutcome>

        func validate() throws {
            guard (1...20).contains(timeout) else { throw ValidationError("--timeout is 1 to 20 seconds.") }
        }

        // The value may come from standard input, so the action is checked once it is read.
        func run() async throws {
            var text = value
            if value == "-" {
                text = String(decoding: try FileHandle.standardInput.readToEnd() ?? Data(), as: UTF8.self)
            }
            let request = ElementAction(ref: ref, kind: action.kind, value: text, timeout: .seconds(timeout))
            do {
                try request.validate()
            } catch {
                throw ValidationError(String(describing: error))
            }
            let service = makeService()
            let machine = try await runningMachine(target.machine, in: service)
            let outcome = try await service.actAndVerify(request, in: machine.id)
            if output.json {
                try output.printJSON(outcome)
                return
            }
            print(outcome.verification)
            if let element = outcome.result.element {
                print(AccessibilityOutline.command.line(element))
            }
        }
    }
}

// An action as `vm act` takes it, its words joined with -.
struct ElementActionArgument: ExpressibleByArgument {
    var kind: ElementActionKind

    init?(argument: String) {
        guard let kind = ElementActionKind.allCases.first(where: { Self.name(of: $0) == argument }) else { return nil }
        self.kind = kind
    }

    static func name(of kind: ElementActionKind) -> String {
        switch kind {
        case .setValue: "set-value"
        case .scrollIntoView: "scroll-into-view"
        default: kind.rawValue
        }
    }

    static var allValueStrings: [String] { ElementActionKind.allCases.map(name) }
}

extension AccessibilityOutline {
    static let command = AccessibilityOutline(actionName: ElementActionArgument.name)
}
