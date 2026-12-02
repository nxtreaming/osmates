import ArgumentParser
import Foundation
import OSMatesClients
import OSMatesPlatform

// The disc in a machine's DVD drive: the person's, so agents get no tool for it (ADR-0152).
extension VirtualMachineCommand {
    struct Disc: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "disc",
            abstract: "Insert, change or eject the disc in a machine's DVD drive, while it runs or is shut down.",
            discussion: """
                Every machine has a DVD drive. A disc goes in while the machine runs, and a shut-down machine keeps \
                it for its next start. The image is opened by its path at each start, so a moved image leaves the \
                drive empty.

                Windows shows the drive with its letter. Linux and macOS see a USB disk, and take an image only from \
                this Mac's own disk.

                A guest that holds its disc is asked to eject it and has 10 seconds. One that keeps it exits 75, \
                unless --force. A suspended machine keeps its disc until it starts, or until \
                `osmates vm stop --discard`.

                Discs in a machine's window: https://osmates.com/docs/window

                Examples:
                $ osmates vm disc insert win ~/Downloads/drivers.iso
                $ osmates vm disc eject win
                """,
            subcommands: [Insert.self, Eject.self])

        struct Insert: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Put a disc in the drive, in place of the one there.")

            @Argument(help: "The machine's name or identifier.")
            var machine: String

            @Argument(
                help: ArgumentHelp(
                    "An ISO or CDR image.",
                    discussion: """
                        Name the file itself: a link or a Finder alias is refused. A Linux machine without a display \
                        that started without a disc takes one only while shut down.
                        """),
                completion: .file(extensions: ["iso", "cdr"]))
            var image: String

            @Option(help: "The drive, from 1.")
            var drive = 1

            @Flag(
                help: ArgumentHelp(
                    "Take out a disc the guest holds.",
                    discussion: """
                        Linux always holds its disc, and Windows does while a program locks it. A program reading the \
                        disc then loses it.
                        """))
            var force = false

            func run() async throws {
                print(try await commandLine().insert(image, into: machine, drive: drive, force: force))
            }
        }

        struct Eject: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Take the disc out of the drive.")

            @Argument(help: "The machine's name or identifier.")
            var machine: String

            @Option(help: "The drive, from 1.")
            var drive = 1

            @Flag(
                help: ArgumentHelp(
                    "Take out a disc the guest holds.",
                    discussion: """
                        Linux always holds its disc, and Windows does while a program locks it. A program reading the \
                        disc then loses it.
                        """))
            var force = false

            func run() async throws {
                print(try await commandLine().eject(from: machine, drive: drive, force: force))
            }
        }

        static func commandLine() -> DiscCommandLine {
            DiscCommandLine(service: makeService(), folder: .currentDirectory(), choose: HostDiscImages.chosen)
        }
    }
}
