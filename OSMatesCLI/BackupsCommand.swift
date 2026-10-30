import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesXPC

// The person's backup setting, which osmatesd keeps and applies to every machine bundle (ADR-0124).
struct BackupsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "backups",
        abstract: "Put machines in Time Machine backups, or leave them out.",
        discussion: """
            Machines are left out by default: their disks are large and change while they run. The setting holds \
            for every machine, those made later included, and `osmates status` shows it. Snapshots stay on this Mac \
            and do not replace a backup.
            """,
        subcommands: [Include.self, Exclude.self]
    )

    struct Include: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Back up every machine with Time Machine.",
            discussion: """
                Each backup then copies every machine's whole bundle: its disk, snapshots and saved memory, and a \
                running machine's disk as it is mid-write. An exclusion you set on a machine's bundle with tmutil \
                addexclusion goes too; folders you exclude in Time Machine's settings stay excluded.
                """)

        func run() async throws {
            try await makeService().setMachineBackups(included: true)
            print("Time Machine backs up machines.")
        }
    }

    struct Exclude: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Leave every machine out of Time Machine backups.",
            discussion: "Backups made before keep their copies of machines.")

        func run() async throws {
            try await makeService().setMachineBackups(included: false)
            print("Time Machine leaves machines out.")
        }
    }
}
