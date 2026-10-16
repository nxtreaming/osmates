import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesDomain

struct SnapshotCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "snapshot",
        abstract: "Take, list, revert to and delete snapshots of library machines.",
        subcommands: [Create.self, List.self, Revert.self, Delete.self]
    )

    struct Create: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Snapshot a machine's disk, and its memory with --memory.",
            discussion: """
                A running machine pauses for the snapshot and then keeps running: for a fraction of a second, longer \
                for a disk image in many pieces, which `vm info` reports and `vm compact` fixes, and about half a \
                second more per GiB of memory in use with --memory.
                """
        )

        @Argument(help: "The machine's name or identifier.")
        var machine: String

        @Option(help: "A name for the snapshot. Defaults to the time.")
        var name: String?

        @Flag(help: "Also save the machine's memory, so that reverting resumes it where it was. It must be running.")
        var memory = false

        @OptionGroup var output: OutputOptions

        func run() async throws {
            let snapshot = try await makeService().createSnapshot(of: machine, named: name, includingMemory: memory)
            if output.json {
                try output.printJSON(snapshot)
                return
            }
            print(
                "Took snapshot \"\(snapshot.name)\" of \(machine)\(snapshot.includesMemory ? " with its memory" : "")."
                    + (snapshot.caveat.map { " \($0)" } ?? ""))
        }
    }

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List a machine's snapshots, oldest first.")

        @Argument(help: "The machine's name or identifier.")
        var machine: String

        @OptionGroup var output: OutputOptions

        func run() async throws {
            let snapshots = try await makeService().snapshots(of: machine)
            if output.json {
                try output.printJSON(snapshots)
                return
            }
            for snapshot in snapshots {
                print(
                    "\(snapshot.id)  \(snapshot.createdAt.formatted(.iso8601))  \(snapshot.name) (\(snapshot.contents))"
                )
            }
        }
    }

    struct Revert: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Return a machine to a snapshot.",
            discussion: """
                A running machine is shut down first. A snapshot with memory resumes the machine where it was; one \
                without boots it again if it was running. What the machine wrote since the snapshot is lost.
                """
        )

        @Argument(help: "The machine's name or identifier.")
        var machine: String

        @Argument(help: "The snapshot's name or identifier.")
        var snapshot: String

        func run() async throws {
            let status = try await makeService().revert(machine, to: snapshot)
            print("Reverted \(status.name) to \"\(snapshot)\"; it is \(status.state.rawValue).")
        }
    }

    struct Delete: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Delete a snapshot.")

        @Argument(help: "The machine's name or identifier.")
        var machine: String

        @Argument(help: "The snapshot's name or identifier.")
        var snapshot: String

        func run() async throws {
            try await makeService().deleteSnapshot(snapshot, of: machine)
            print("Deleted snapshot \"\(snapshot)\" of \(machine).")
        }
    }
}
