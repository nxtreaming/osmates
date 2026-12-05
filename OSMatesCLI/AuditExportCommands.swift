import ArgumentParser
import Darwin
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesPlatform
import OSMatesXPC

// The trail as an export an organization's own store keeps, and the daily export into a folder (ADR-0196).
extension AuditCommand {
    struct Export: AsyncParsableCommand, JSONCommand, CommandExitStatuses {
        static let exitStatuses = [ExitStatus.checkFailed]

        static let configuration = CommandConfiguration(
            abstract: "Export the trail, or a time range of it, as JSON Lines with each record's hash.",
            discussion: """
                Writes a header line, then the trail's lines as they are stored, each with its hash and the hash of \
                the record before it, then an end line with what the check of the range's chain found. Its schema \
                is files/audit-export.json in the API reference. The range runs from the first record at or after \
                --since, or the trail's first, to the first record past --until, or the export's own start. Exits 1, \
                naming the first bad record, when the range's chain is broken, after writing the export. Exporting \
                needs OSMates Team.
                """)

        @Option(
            help: "From the first record at or after this time, such as 2026-10-28 or 2026-10-28T07:03:12Z.",
            transform: AuditCommand.Show.date)
        var since: Date?

        @Option(help: "Up to this time. Default: when the export starts.", transform: AuditCommand.Show.date)
        var until: Date?

        @Option(
            help: "Only the records of this machine, by its name, host name or identifier, also once it is deleted.")
        var machine: String?

        @Option(help: "Only the records of this agent client, by its name as `audit show` prints it.")
        var client: String?

        @Option(
            help: ArgumentHelp(
                "A new file, a folder for osmates-audit-<time>.jsonl, or - for standard output. Default: the current "
                    + "folder.",
                valueName: "file"))
        var to: String?

        @OptionGroup var output: OutputOptions<AuditExportResult>

        func validate() throws {
            if output.json, to == "-" {
                throw ValidationError("--json prints the result on standard output; name a file with --to.")
            }
            if let since, let until, until < since {
                throw ValidationError("--until is before --since.")
            }
        }

        func run() async throws {
            let service = makeService()
            try await service.require(.auditExport, .add)
            let writer: any AuditExportWriter
            if to == "-" {
                writer = StandardOutputExport()
            } else {
                let path = ImageCacheCommand.Move.absolute(to ?? AuditExport.name(at: .now))
                var isFolder: ObjCBool = false
                // A folder takes the export under the name the daily export gives it.
                writer =
                    FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) && isFolder.boolValue
                    ? try FileAuditExportFiles().create(AuditExport.name(at: .now), in: path, unique: true)
                    : try FileAuditExportFiles().create(
                        (path as NSString).lastPathComponent, in: (path as NSString).deletingLastPathComponent,
                        unique: false)
            }
            let request = AuditExportRequest(since: since, until: until, machine: machine, client: client)
            let task = Task {
                try await AuditExporter(audit: service, version: OSMatesCommand.configuration.version).export(
                    request, to: writer)
            }
            let signals = onFirstSignal(of: [SIGINT, SIGTERM]) { _ in task.cancel() }
            let outcome = await task.result
            for source in signals {
                source.cancel()
            }
            let result: AuditExportResult
            do {
                result = try outcome.get()
            } catch is CancellationError {
                throw CommandLineFailure.interrupted(Explanation(problem: "Control-C stopped the export."))
            }
            if output.json {
                try output.printJSON(result)
            } else {
                for line in Self.lines(result) {
                    // Standard output holds the export itself then.
                    if to == "-" {
                        printError(line)
                    } else {
                        printNow(line)
                    }
                }
            }
            let problems = result.chain.problems
            if problems > 0 {
                throw CommandLineFailure.checkFailed(
                    Explanation(
                        problem: problems == 1
                            ? "The trail's chain has a problem." : "The trail's chain has \(problems) problems."))
            }
        }

        static func lines(_ result: AuditExportResult) -> [String] {
            let chain = result.chain
            var lines = [
                "Exported \(result.records) records to \(result.file)"
                    + (chain.first.map { first in ", records \(first) to \(chain.last ?? first)" } ?? "") + "."
            ]
            if let problem = chain.problem {
                lines.append("First problem: \(problem)")
            }
            for range in chain.pruned ?? [] {
                lines.append("Retention removed records \(range.first) to \(range.last) before the export.")
            }
            return lines
        }
    }

    struct Schedule: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Show, set or turn off the daily export of the trail into a folder.",
            discussion: """
                Each day osmatesd exports the records written since the last export into the folder, as `audit \
                export` does, and removes the oldest of its exports past --keep. Each export goes on from the last \
                record of the one before, so a folder's exports chain to each other. The first export to a folder \
                holds the whole trail. A folder or count your organization sets in a configuration profile wins and \
                can't be changed here. Exporting needs OSMates Team.
                """)

        @Argument(help: "The folder the exports go to; it is made when it doesn't exist.", completion: .directory)
        var folder: String?

        @Option(help: "How many exports the folder keeps. Default: 30.")
        var keep: Int?

        @Flag(help: "Turn the daily export off.")
        var off = false

        @OptionGroup var output: OutputOptions<AuditExportScheduleStatus>

        func validate() throws {
            guard !off || (folder == nil && keep == nil) else {
                throw ValidationError("--off takes no folder or --keep.")
            }
            if let keep, !AuditExportSetting.keepRange.contains(keep) {
                throw ValidationError(
                    "--keep takes \(AuditExportSetting.keepRange.lowerBound) to "
                        + "\(AuditExportSetting.keepRange.upperBound).")
            }
        }

        func run() async throws {
            let service = makeService()
            let status =
                folder == nil && keep == nil && !off
                ? try await service.auditExportSchedule()
                : try await service.changeAuditExportSchedule(
                    AuditExportChange(folder: folder.map(ImageCacheCommand.Move.absolute), keep: keep, off: off))
            if output.json {
                try output.printJSON(status)
                return
            }
            for line in Self.lines(status) {
                printNow(line)
            }
        }

        static func lines(_ status: AuditExportScheduleStatus) -> [String] {
            guard let folder = status.folder else { return ["The trail is not exported each day."] }
            var lines = ["Each day the trail is exported to \(folder), which keeps \(status.keep) exports."]
            if !status.managed.isEmpty {
                lines.append(
                    "Your organization sets " + status.managed.map(\.rawValue).joined(separator: " and ") + ".")
            }
            if let last = status.last {
                let time = last.time.formatted(.iso8601)
                switch last.outcome {
                case .exported:
                    lines.append(
                        "Last export: \(last.file ?? "") at \(time), \(last.records ?? 0) records"
                            + ((last.chain?.problems ?? 0) > 0 ? ", \(last.chain?.problems ?? 0) problems." : "."))
                    if let problem = last.chain?.problem {
                        lines.append("First problem: \(problem)")
                    }
                case .refused: lines.append("Last export at \(time) was refused: \(last.reason ?? "")")
                case .failed: lines.append("Last export at \(time) failed: \(last.reason ?? "")")
                }
            }
            if let next = status.next {
                lines.append("Next export: \(next.formatted(.iso8601)).")
            }
            return lines
        }
    }
}

// The export on standard output, which nothing takes back once written; the exporter writes it off the main actor.
nonisolated final class StandardOutputExport: AuditExportWriter {
    let path = "-"

    func write(_ data: Data) throws {
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    func finish() throws {}

    func discard() {}
}
