import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesPlatform
import OSMatesXPC

// Recordings of agents' sessions on the machines the person chose to record (ADR-0101).
struct RecordingsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "recordings",
        abstract: "List, show and export recordings of agents' sessions.",
        discussion: """
            A machine whose recording is on, with `osmates vm set <machine> --record on` or the agent-sandbox \
            preset, keeps each agent's session on it: the screenshots the agent got, a screen after each of its \
            steps while it held the machine, the accessibility trees it read, its programs' output and the lines the \
            machine's egress log got; --record video adds a video of the display while the agent held the machine, \
            and --record trajectory every input timed on it and a tree after each step. \
            OSMates keeps a recording 14 days, outside Time Machine, at most 10 GiB for all of them. Agents can't \
            read recordings through OSMates; programs that run as your user can.

            export writes an Agent Trajectory Interchange Format (ATIF) v1.6 folder, which other tools read. A cast \
            holds what an untrusted guest printed: play it in asciinema's web player, not in your terminal.
            """,
        subcommands: [List.self, Show.self, Export.self],
        defaultSubcommand: List.self)

    struct List: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "List recordings, oldest first, or a machine's.")

        @Argument(help: "A machine's name, host name or identifier; a deleted one's name or identifier.")
        var machine: String?

        @OptionGroup var output: OutputOptions<[RecordingSummary]>

        func run() async throws {
            let service = makeService()
            let recordings = try await service.recordings(
                machine: await MachineArgument.recorded(machine, in: service))
            if output.json {
                try output.printJSON(recordings)
                return
            }
            for recording in recordings {
                let size = ByteCountFormatter.string(fromByteCount: Int64(recording.bytes), countStyle: .file)
                printNow(
                    [
                        recording.id.description, recording.name, recording.client ?? "unknown client",
                        recording.opened.formatted(.iso8601),
                        recording.closed.map { "closed \($0.formatted(.iso8601))" } ?? "open",
                        recording.calls.map { "\($0) calls" }, size,
                    ].compactMap(\.self).joined(separator: "  "))
            }
        }
    }

    struct Show: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Show a recording's steps, a line each, without what its programs printed or its trees.",
            discussion: """
                Each step has its time, its tool and JSON-RPC id, its requests, how it ended, the lines of \
                egress.jsonl it got and the screens it shows. --json prints the ATIF document, with the recording's \
                own files as its paths, which is an export and needs OSMates Pro.
                """)

        @Argument(help: "The recording, such as rec-0123456789ab.", transform: RecordingsCommand.recording)
        var recording: RecordingID

        @OptionGroup var output: OutputOptions<TrajectoryDocument>

        func run() async throws {
            let service = makeService()
            if output.json {
                try await service.require(.recordingExport, .add)
            }
            let export = try await RecordingTrajectory(recordings: service, audit: service).build(
                recording, paths: .absolute)
            if output.json {
                try output.printDocument(export.document)
                return
            }
            let machine = export.machine
            printNow(
                "\(recording) of \(machine.name) (\(machine.id)), \(export.document.agent.name)'s session "
                    + "\(export.document.sessionID)" + (export.isOpen ? ", open." : "."))
            for step in export.document.steps {
                printNow(Self.line(step))
            }
            for problem in export.problems {
                printNow("Problem: \(problem)")
            }
            for note in export.notes {
                printNow("Note: \(note)")
            }
        }

        static func line(_ step: TrajectoryStep) -> String {
            var parts = ["\(step.stepID)", step.timestamp ?? "-"]
            let content = step.observation?.results.flatMap(\.content) ?? []
            if let call = step.toolCalls?.first {
                parts.append("\(call.functionName) #\(call.toolCallID)")
                let ops = step.extra?.osmates.requests?.map(\.op) ?? []
                if !ops.isEmpty {
                    parts.append(ops.joined(separator: ","))
                }
                if let outcome = content.first(where: { $0.type == .text })?.text {
                    parts.append(outcome)
                }
            } else {
                parts.append(step.message)
            }
            if let egress = step.extra?.osmates.egress {
                parts.append(
                    "egress "
                        + egress.map { $0.first == $0.last ? "\($0.first)" : "\($0.first)-\($0.last)" }.joined(
                            separator: ","))
            }
            let screens = content.compactMap(\.source?.path)
            if !screens.isEmpty {
                parts.append(
                    (step.extra?.osmates.unchanged == true ? "unchanged " : "") + screens.joined(separator: " "))
            }
            return parts.joined(separator: "  ")
        }
    }

    struct Export: AsyncParsableCommand, CommandExitStatuses {
        static let exitStatuses = [ExitStatus.checkFailed]

        static let configuration = CommandConfiguration(
            abstract: "Export a recording as an ATIF v1.6 trajectory.",
            discussion: """
                Writes trajectory.json with images/, trees/, casts/, video/, egress.jsonl and, at the trajectory \
                level, inputs/ beside it into a new or empty folder, checking each file's SHA-256 against the \
                recording's index while it copies and the index against the audit trail. Exits 1, naming what \
                differs or is missing, or a recording that is still open, after writing the rest. A call the trail \
                has no result for, such as one osmatesd's exit cut, is only a note. Exporting needs OSMates Pro.
                """)

        @Argument(help: "The recording, such as rec-0123456789ab.", transform: RecordingsCommand.recording)
        var recording: RecordingID

        @Option(help: ArgumentHelp("The folder to write. Default: ./<recording>.", valueName: "folder"))
        var to: String?

        func run() async throws {
            let service = makeService()
            try await service.require(.recordingExport, .add)
            let export = try await RecordingTrajectory(recordings: service, audit: service).build(
                recording, paths: .relative)
            let folder = URL(
                filePath: to ?? recording.description, directoryHint: .isDirectory,
                relativeTo: URL.currentDirectory())
            let problems =
                try await RecordingExportWriter(files: HostFiles()).write(
                    export, to: folder.path(percentEncoded: false)) + export.problems
            printNow(
                "Exported \(recording) to \(folder.path(percentEncoded: false)): \(export.document.steps.count) "
                    + "steps, \(export.files.count) files.")
            for problem in problems {
                printNow("Problem: \(problem)")
            }
            for note in export.notes {
                printNow("Note: \(note)")
            }
            if !problems.isEmpty {
                throw CommandLineFailure.checkFailed(
                    Explanation(
                        problem: problems.count == 1
                            ? "The export has a problem." : "The export has \(problems.count) problems."))
            }
        }
    }

    static func recording(_ text: String) throws -> RecordingID {
        guard let id = RecordingID(text) else {
            throw ValidationError("\(text) is not a recording, such as rec-0123456789ab.")
        }
        return id
    }
}
