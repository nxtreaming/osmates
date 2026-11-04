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
                Every machine has a DVD drive. An ISO or CDR image goes in while the machine runs, and a shut-down \
                machine keeps it for its next start. The image is opened by its path at each start: move it, and the \
                drive starts empty. A link or a Finder alias is refused: name the file itself. Windows shows the \
                drive with its letter; Linux and macOS see a USB disk, which they mount by themselves or with \
                mount -o ro. Linux and macOS machines take an image only from this Mac's own disk.

                A running guest that holds its disc, as Linux always does and Windows does while a program locks \
                it, is asked to eject it and has 10 seconds; one that keeps it exits 75, and --force takes it out \
                anyway, as a program reading it then loses it. A Linux machine without a display that started \
                without a disc takes one only while shut down. A suspended machine keeps the disc its saved memory \
                holds: start it, or discard the memory with vm stop --discard, to change it.
                """,
            subcommands: [Insert.self, Eject.self])

        struct Insert: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Put a disc in the drive, in place of the one there.")

            @Argument(help: "The machine's name or identifier.")
            var machine: String

            @Argument(help: "An ISO or CDR image.", completion: .file(extensions: ["iso", "cdr"]))
            var image: String

            @Option(help: "The drive, from 1.")
            var drive = 1

            @Flag(help: "Take out a disc the guest holds.")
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

            @Flag(help: "Take out a disc the guest holds.")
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
