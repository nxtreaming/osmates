import ArgumentParser
import Foundation
import OSMatesDomain
import OSMatesMCP

// A shut-down machine becomes a template that `vm clone` makes machines from (ADR-0161).
struct TemplateCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "template",
        abstract: "Make a shut-down machine a template that new machines are cloned from, list templates, and turn one "
            + "back into a machine.",
        discussion: """
            A template never starts or changes, so every machine made from it starts from the same disk. \
            `osmates vm clone <template> <name>` makes one: an APFS clone that takes seconds and no space until it \
            writes, and a machine like any other, whose writes never reach the template. It takes the template's \
            settings, and --snapshot starts it from one of the template's snapshots.
            """,
        subcommands: [Make.self, List.self, Remove.self]
    )

    struct Make: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Make a shut-down machine a template.",
            discussion: """
                From then on it doesn't start, and its settings and disk don't change: `vm start`, `vm set` (with \
                --disk too), `vm egress`, `vm disc`, `vm resize`, `snapshot create`, `snapshot revert` and \
                `vm compact` are refused. It can be cloned, exported and deleted, and its snapshots listed, \
                renamed and deleted. Deleting it leaves the machines made from it as they are: each keeps its own \
                disk. A running, suspended or temporary machine, and one a program owns, is refused. It no longer \
                starts at login. Making a template of a template changes nothing. Making a template needs OSMates \
                Pro.
                """)

        @Argument(help: "The machine's name or identifier.")
        var machine: String

        @OptionGroup var output: OutputOptions<MachineDetails>

        func run() async throws {
            let template = try await makeService().makeTemplate(of: machine)
            if output.json {
                try output.printJSON(template)
                return
            }
            print(
                "\(template.name) is a template. Make a machine from it with "
                    + "`osmates vm clone \(template.name) <name>`.")
        }
    }

    struct List: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "List the templates, each with the machines made from it.",
            discussion: """
                A machine made before the template last changed, as when it was turned back into a machine, run and \
                made a template again, is listed apart: its disk is of the template as it was then.
                """)

        @OptionGroup var output: OutputOptions<[TemplateMachine]>

        func run() async throws {
            let templates = try await makeService().library().templates
            if output.json {
                try output.printJSON(templates)
                return
            }
            for template in templates {
                print(VirtualMachineToolbox.describe(template, cloneWith: "`osmates vm clone`"))
            }
        }
    }

    struct Remove: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Turn a template back into a machine that starts and changes.",
            discussion: """
                The machines made from it keep their disks: once it runs, its writes are its own, as theirs are. \
                Make it a template again to give new machines what it has then; `template list` tells the machines \
                made before apart.
                """)

        @Argument(help: "The template's name or identifier.")
        var template: String

        @OptionGroup var output: OutputOptions<MachineDetails>

        func run() async throws {
            let machine = try await makeService().removeTemplate(of: template)
            if output.json {
                try output.printJSON(machine)
                return
            }
            print("\(machine.name) is a machine again. Start it with `osmates vm start \(machine.name)`.")
        }
    }
}
