import ArgumentParser
import Darwin
import Foundation
import OSMatesAPI
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesXPC

// The audit trail osmatesd keeps of what agents, the app and the command line did with machines (ADR-0098).
struct AuditCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "audit",
        abstract: "Show, check and export the audit trail of what agents and you did with machines.",
        discussion: """
            osmatesd records each agent's call, with its program, tool and machine, and what you change from the app \
            and the command line. The trail keeps no passwords, typed text, clipboard or command arguments. It \
            outlives deleted machines and throwaway clones, and no agent can read or change it through the MCP \
            tools. It keeps records 90 days; past 1 GiB, the oldest files older than 14 days go.
            """,
        subcommands: [Show.self, Machines.self, Verify.self, Export.self, Schedule.self],
        defaultSubcommand: Show.self)

    struct Show: AsyncParsableCommand, JSONCommand {
        // The trail's own lines, as stored, one record a line; a line that is no record passes as it is.
        static let form = JSONForm.lines

        static let configuration = CommandConfiguration(
            commandName: "show",
            abstract: "Show the trail, or a machine's records, oldest first, or newest first with --newest-first.",
            discussion: """
                --newest-first reads the trail from its end back, which takes no machine or session. --json prints \
                the trail's own lines as stored, one record a line.
                """)

        @Argument(help: "A machine's name, host name or identifier; a deleted one's name or identifier.")
        var machine: String?

        @Option(
            help: """
                Only the records of this session: `<pid>@<start>` from a record's `by`, `shortcuts` for the app's \
                Shortcuts actions, or `login` for Start at Login.
                """)
        var session: String?

        @Option(
            help: "Only the records from this time on, such as 2026-10-28 or 2026-10-28T07:03:12Z.",
            transform: AuditCommand.Show.date)
        var since: Date?

        @Flag(help: "Show the newest records first.")
        var newestFirst = false

        @Option(help: "Show at most this many records.")
        var limit: Int?

        @OptionGroup var output: OutputOptions<AuditTrailLine>

        func validate() throws {
            guard !newestFirst || (machine == nil && session == nil) else {
                throw ValidationError("--newest-first reads the whole trail; it takes no machine or --session.")
            }
            guard limit.map({ $0 > 0 }) ?? true else { throw ValidationError("--limit takes a number above 0.") }
        }

        func run() async throws {
            let service = makeService()
            var query = AuditQuery(
                machine: await MachineArgument.recorded(machine, in: service), session: session, since: since,
                newestFirst: newestFirst)
            var left = limit ?? .max
            var next: AuditCursor?
            repeat {
                query.limit = min(AuditQuery.maximumLimit, left)
                let page = try await service.auditRecords(query)
                next = page.next
                for entry in page.entries {
                    if output.json {
                        output.printStored(entry.text)
                    } else if case .success(let parsed) = AuditLine.parse(Data(entry.text.utf8)) {
                        printNow(parsed.record.description)
                    } else {
                        printNow("\(entry.file) line \(entry.line) is not a record of the trail.")
                    }
                }
                left -= page.entries.count
                if newestFirst {
                    query.before = page.next
                } else {
                    query.after = page.next
                }
            } while next != nil && left > 0
        }

        static func date(_ text: String) throws -> Date {
            if let date = try? Date.ISO8601FormatStyle().parse(text) {
                return date
            }
            if let day = try? Date.ISO8601FormatStyle(timeZone: .current).year().month().day().parse(text) {
                return day
            }
            throw ValidationError("\(text) is not a date such as 2026-10-28 or 2026-10-28T07:03:12Z.")
        }
    }

    struct Machines: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "List every machine in the trail, deleted ones and throwaway clones among them.")

        @OptionGroup var output: OutputOptions<[AuditedMachine]>

        func run() async throws {
            let machines = try await makeService().auditMachines()
            if output.json {
                try output.printJSON(machines)
                return
            }
            for machine in machines {
                var parts = [machine.names.joined(separator: ", "), machine.id.description]
                if let created = machine.created {
                    parts.append("created \(created)")
                }
                if let origin = machine.origin {
                    parts.append("from \(origin)")
                }
                if machine.isEphemeral {
                    parts.append("throwaway")
                }
                if let creator = machine.creator {
                    parts.append("by \(creator)")
                }
                if let deleted = machine.deleted {
                    parts.append("deleted \(deleted)")
                }
                parts.append("\(machine.records) records")
                print(parts.joined(separator: "  "))
            }
        }
    }

    struct Verify: AsyncParsableCommand, JSONCommand, CommandExitStatuses {
        static let exitStatuses = [ExitStatus.checkFailed]

        static let configuration = CommandConfiguration(
            abstract: "Check the trail's chain, its heads in the system log and copies kept elsewhere.",
            discussion: """
                Names the file and line of each record that was changed, rewritten, deleted or moved. With --against, \
                also checks a kept copy of the trail's files, such as Time Machine's, or exports `audit export` wrote, \
                and each of their lines against the trail. Exits 1 when it finds a problem.
                """)

        @Option(
            name: .customLong("against"),
            help: "A kept copy of the trail or an export: a .jsonl file or a folder of them. Repeat it for more.")
        var copies: [String] = []

        @OptionGroup var output: OutputOptions<Report>

        struct Report: Codable {
            var trail: AuditVerification
            var copies: [CopyReport]
            var problems: Int
        }

        struct CopyReport: Codable {
            var path: String
            var files: Int
            var problems: [AuditProblem]
        }

        func run() async throws {
            let service = makeService()
            let trail = try await service.verifyAudit()
            var copies: [CopyReport] = []
            for path in self.copies {
                let (kept, exports) = try Self.read(path)
                var problems =
                    kept.isEmpty ? [] : AuditChain.verify(kept, heads: [], now: .now, startsAnywhere: true).problems
                for export in exports {
                    problems += AuditExportReading.read(export.data, name: export.name).problems
                }
                let files = kept + exports
                let seqs = files.flatMap { AuditLine.lines(of: $0.data).lines }.compactMap { line -> UInt64? in
                    if case .success(let parsed) = AuditLine.parse(line) { parsed.record.seq } else { nil }
                }
                if let first = seqs.min(), let last = seqs.max() {
                    let lines = try await Self.trailLines(first...last, from: service)
                    problems += AuditChain.compare(copy: files, trail: lines, pruned: trail.pruned, now: .now)
                }
                copies.append(CopyReport(path: path, files: files.count, problems: problems))
            }
            let count = trail.problems.count + copies.reduce(0) { $0 + $1.problems.count }
            if output.json {
                try output.printJSON(Report(trail: trail, copies: copies, problems: count))
            } else {
                Self.show(trail)
                for copy in copies {
                    print("Checked \(copy.files) files of the copy in \(copy.path).")
                    for problem in copy.problems {
                        print(problem)
                    }
                }
            }
            if count > 0 {
                throw CommandLineFailure.checkFailed(
                    Explanation(
                        problem: count == 1 ? "The check found a problem." : "The check found \(count) problems."))
            }
        }

        static func show(_ trail: AuditVerification) {
            let records = trail.first.map { first in "records \(first) to \(trail.last ?? first)" } ?? "no records"
            let span = trail.from.map { from in ", \(from) to \(trail.to ?? from)" } ?? ""
            print("Checked \(trail.files) files, \(records)\(span).")
            for problem in trail.problems {
                print(problem)
            }
            for gap in trail.gaps {
                print("\(gap.count) records could not be written from \(gap.from) to \(gap.to): \(gap.reason).")
            }
            for prune in trail.prunes {
                print("Retention removed records \(prune.first) to \(prune.last) (\(prune.file)) at \(prune.time).")
            }
            if let head = trail.head {
                let logged = trail.headsChecked - 1
                print(
                    "Head: record \(head.seq) (\(head.file) line \(head.line)); \(trail.headsMatched) of "
                        + "\(trail.headsChecked) heads matched, osmatesd's and \(max(0, logged)) from the system log"
                        + (trail.headsPruned > 0 ? ", \(trail.headsPruned) in records retention removed." : "."))
            }
            for note in trail.notes {
                print(note)
            }
        }

        // The copy's own files, and the exports apart, which begin with their header; a backup the terminal may not read
        // says what it needs.
        static func read(_ path: String) throws -> (files: [AuditFile], exports: [AuditFile]) {
            let url = URL(filePath: (path as NSString).expandingTildeInPath)
            do {
                var isFolder: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isFolder)
                else { throw ValidationError("\(path) does not exist.") }
                let urls =
                    isFolder.boolValue
                    ? try FileManager.default.contentsOfDirectory(atPath: url.path(percentEncoded: false))
                        .filter { AuditFile.firstSeq(of: $0) != nil || AuditExport.isExport($0) }
                        .map { url.appending(path: $0) } : [url]
                let read = try urls.map { AuditFile(name: $0.lastPathComponent, data: try Data(contentsOf: $0)) }
                let isExport = { (file: AuditFile) in
                    AuditLine.lines(of: file.data).lines.first.map {
                        (try? JSONDecoder().decode(AuditExportHeader.self, from: $0)) != nil
                    } ?? false
                }
                return (read.filter { !isExport($0) }, read.filter(isExport))
            } catch let error as CocoaError where error.code == .fileReadNoPermission {
                throw ValidationError(
                    "\(path) cannot be read: macOS keeps backups from programs without Full Disk Access. Give the "
                        + "terminal Full Disk Access in System Settings > Privacy & Security, or copy the files first.")
            }
        }

        static func trailLines(_ seqs: ClosedRange<UInt64>, from service: XPCVirtualMachineService) async throws
            -> [UInt64: Data]
        {
            var lines: [UInt64: Data] = [:]
            var query = AuditQuery(seqs: seqs)
            repeat {
                let page = try await service.auditRecords(query)
                for entry in page.entries {
                    let line = Data(entry.text.utf8)
                    if case .success(let parsed) = AuditLine.parse(line) {
                        lines[parsed.record.seq] = line
                    }
                }
                query.after = page.next
            } while query.after != nil
            return lines
        }
    }
}
