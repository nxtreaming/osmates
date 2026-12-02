import ArgumentParser
import Darwin
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesPlatform

// An agent's task on throwaway clones as trajectories, and their export for training (ADR-0203).
struct TrajectoryCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "trajectory",
        abstract: "Run an agent's task in throwaway clones as trajectories, and pack them for training.",
        discussion: """
            run clones a machine or template --count times, runs your agent's program on the Mac against each clone, \
            and writes each clone's recorded session as a trajectory entry: an ATIF v1.6 trajectory.json, \
            events.jsonl with every input timed on the video, the screens, trees, program output and video, and \
            entry.json with the task, its outcome and each file's SHA-256. Each clone is deleted whatever happens. \
            Entries stay in the folder you name; nothing is uploaded. export copies entries into a new folder with \
            manifest.json and SHA256SUMS, checking every file. Needs OSMates Pro.
            """,
        subcommands: [Run.self, Capture.self, Export.self])

    struct Run: AsyncParsableCommand, JSONCommand, CommandExitStatuses {
        static let exitStatuses: [ExitStatus] = [.checkFailed]

        static let configuration = CommandConfiguration(
            abstract: "Run one task on several throwaway clones and write a trajectory entry for each.",
            discussion: """
                The agent's program runs on the Mac, in the current folder, once a clone's guest agent answers. It \
                drives the clone with `osmates agent` or MCP. Allow it on the source machine first, and each clone \
                allows it the same.

                OSMATES_MACHINE names the clone, OSMATES_TASK and OSMATES_TASK_ID the task, and \
                OSMATES_TRAJECTORY_FOLDER the clone's entry. Each clone records at the trajectory level.

                Exits 0 when every clone gave an entry and was deleted, whatever the task's outcome, 1 otherwise, and \
                130 after Control-C.

                Entries and their format: https://osmates.com/docs/trajectories

                Examples:
                $ osmates trajectory run dev --task 'Install nginx' --count 4 -- python3 agent.py
                $ osmates trajectory run dev --task 'Fix the build' --check check.sh -- ./agent
                """)

        @Argument(help: "The machine or template to clone.")
        var machine: String

        @Option(help: "What the agent is asked to do.")
        var task: String

        @Option(name: .customLong("task-id"), help: "A name for the task in the entries.")
        var taskID = "task"

        @Option(help: "How many clones run the task.")
        var count = 1

        @Option(
            help: ArgumentHelp(
                "A script that runs in each clone after the agent; its exit 0 passes the task.",
                discussion: """
                    It runs as the clone's administrator, with /bin/sh on Linux and macOS and Windows PowerShell on \
                    Windows. Without it, the agent's exit passes or fails the task.
                    """,
                valueName: "file"))
        var check: String?

        @Option(help: "Run at most this many clones at once. Default: as many as the Mac allows.")
        var parallel: Int?

        @Option(help: "Seconds the agent's program takes at most on each clone.")
        var timeout = Int(TrajectoryRunRequest.defaultTimeout.components.seconds)

        @Option(
            help: ArgumentHelp(
                "A new or empty folder for the entries and run.json. Default: ./trajectories-<date>-<time>.",
                valueName: "folder"))
        var to: String?

        @OptionGroup var output: OutputOptions<TrajectoryRunResult>

        @Argument(parsing: .postTerminator, help: "The agent's program on the Mac and its arguments, after --.")
        var agent: [String] = []

        func validate() throws {
            guard !agent.isEmpty else { throw ValidationError("Give the agent's program after --.") }
            guard TrajectoryRunRequest.counts.contains(count) else {
                throw ValidationError(
                    "--count is \(TrajectoryRunRequest.counts.lowerBound) to \(TrajectoryRunRequest.counts.upperBound)."
                )
            }
            if let parallel, parallel < 1 { throw ValidationError("--parallel is 1 or more.") }
            guard timeout >= 1 else { throw ValidationError("--timeout is 1 second or more.") }
            guard TrajectoryTask.isID(taskID) else {
                throw ValidationError("--task-id is 1 to 128 letters, digits, dots, underscores and hyphens.")
            }
            guard !task.isEmpty, task.utf8.count <= TrajectoryTask.maximumInstruction else {
                throw ValidationError("--task is 1 to \(TrajectoryTask.maximumInstruction) bytes.")
            }
        }

        func run() async throws {
            let folder = try TrajectoryCommand.folder(to, default: "trajectories")
            let service = makeService()
            let batch = TrajectoryBatch(
                machines: ServiceTrajectoryMachines(service: service), programs: HostAgentPrograms(),
                entries: TrajectoryCapture(recordings: service, audit: service, files: HostFiles()), editions: service,
                owner: getpid())
            let script = try check.map { path in
                let path = VirtualMachineCommand.Copy.absolute(path)
                do {
                    return try Data(contentsOf: URL(filePath: path))
                } catch {
                    throw ValidationError("\(path) can't be read: \(error.localizedDescription)")
                }
            }
            var program = agent
            if program[0].contains("/") {
                program[0] = VirtualMachineCommand.Copy.absolute(program[0])
            }
            let request = TrajectoryRunRequest(
                source: machine, task: TrajectoryTask(id: taskID, instruction: task), count: count, agent: program,
                workingDirectory: FileManager.default.currentDirectoryPath, parallel: parallel, folder: folder,
                timeout: .seconds(timeout))
            let plan = try await batch.plan(request, check: script)
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            printError(
                "Running \(count) \(count == 1 ? "clone" : "clones") of \(plan.source.name), \(plan.concurrent) at "
                    + "once, into \(folder).")
            let task = Task { await batch.run(plan, events: { printError(Self.line($0)) }) }
            let signals = onFirstSignal(of: [SIGINT, SIGTERM]) { _ in
                printError("Cancelling the run; each agent ends and each clone is deleted before it ends.")
                task.cancel()
            }
            let result = await task.value
            for source in signals {
                source.cancel()
            }
            try CommandLineJSON.document(result).write(
                to: URL(filePath: folder + "/" + TrajectoryPaths.run), options: .atomic)
            if output.json {
                try output.printJSON(result)
            } else {
                for clone in result.clones {
                    printNow(Self.summary(clone))
                }
                printNow(
                    "\(result.collected) of \(result.clones.count) entries in \(folder): \(result.passed) passed, "
                        + "\(result.failed) failed.")
            }
            if task.isCancelled {
                throw CommandLineFailure.interrupted(Explanation(problem: "Control-C cancelled the run."))
            }
            guard result.collected == result.clones.count else {
                let short = result.clones.filter { !$0.isCollected }.map(\.clone)
                throw CommandLineFailure.checkFailed(
                    Explanation(
                        problem: "\(short.count) of \(result.clones.count) clones gave no entry or stayed: "
                            + short.joined(separator: ", ") + ".",
                        suggestion: "See \(folder)/\(TrajectoryPaths.run)."))
            }
        }

        static func line(_ event: TrajectoryBatch.Event) -> String {
            switch event {
            case .cloning(let clone): "\(clone): cloning."
            case .starting(let clone): "\(clone): starting."
            case .agent(let clone): "\(clone): running the agent."
            case .checking(let clone): "\(clone): checking."
            case .deleting(let clone): "\(clone): deleting."
            case .ended(let result): summary(result)
            }
        }

        static func summary(_ clone: TrajectoryCloneResult) -> String {
            var line = "\(clone.clone): \(clone.outcome.result.rawValue) in \(clone.elapsed.wholeSeconds) s"
            if !clone.entries.isEmpty {
                line += ", " + clone.entries.joined(separator: ", ")
            }
            if let problem = clone.failure?.explanation.description ?? clone.problems.first {
                line += ": " + (problem.split(separator: "\n").first.map(String.init) ?? problem)
            } else {
                line += "."
            }
            return line
        }
    }

    struct Export: AsyncParsableCommand, JSONCommand, CommandExitStatuses {
        static let exitStatuses: [ExitStatus] = [.checkFailed]

        static let configuration = CommandConfiguration(
            abstract: "Pack trajectory entries for training, with a manifest and checksums.",
            discussion: """
                Takes entries' folders or folders of entries, such as a run's, and copies each entry's files into a \
                new or empty folder, checking each against the SHA-256 its entry.json gives. The folder gets \
                manifest.json, with every entry's task, outcome and size, and SHA256SUMS, which `shasum -a 256 -c \
                SHA256SUMS` checks. An entry that does not match is left out, and the command exits 1 after writing \
                the rest. Needs OSMates Pro.
                """)

        @Argument(help: "Trajectory entries, or folders of them such as a run's.")
        var folders: [String] = []

        @Option(
            help: ArgumentHelp(
                "The folder to write. Default: ./trajectories-export-<date>-<time>.", valueName: "folder"))
        var to: String?

        @Option(help: ArgumentHelp("Keep only entries with this outcome; repeat for more.", valueName: "outcome"))
        var outcome: [VerdictArgument] = []

        @OptionGroup var output: OutputOptions<TrajectoryExportResult>

        func validate() throws {
            guard !folders.isEmpty else { throw ValidationError("Name an entry or a run's folder.") }
        }

        func run() async throws {
            let folder = try TrajectoryCommand.folder(to, default: "trajectories-export")
            let result = try await TrajectoryExport(files: HostFiles(), editions: makeService()).export(
                folders.map(VirtualMachineCommand.Copy.absolute), to: folder,
                outcomes: outcome.isEmpty ? nil : Set(outcome.map(\.verdict)))
            if output.json {
                try output.printJSON(result)
            } else {
                printNow("Exported \(result.entries) entries, \(result.files) files, to \(result.folder).")
                for skipped in result.skipped {
                    printNow("Left out \(skipped.path): \(skipped.problem)")
                }
            }
            if !result.skipped.isEmpty {
                throw CommandLineFailure.checkFailed(
                    Explanation(
                        problem: result.skipped.count == 1
                            ? "An entry was left out." : "\(result.skipped.count) entries were left out."))
            }
        }
    }

    struct Capture: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Write one recording as a trajectory entry, with its task and outcome.",
            discussion: """
                For a session you recorded yourself: a recording of a machine set to `osmates vm set <machine> \
                --record trajectory` has every input and a tree after each step; one of another level gives an entry \
                without events. --to names a new or empty folder, ./<recording> by default. Needs OSMates Pro.
                """)

        @Argument(help: "The recording, such as rec-0123456789ab.", transform: RecordingsCommand.recording)
        var recording: RecordingID

        @Option(help: "What the agent was asked to do.")
        var task: String

        @Option(name: .customLong("task-id"), help: "A name for the task in the entry.")
        var taskID = "task"

        @Option(help: ArgumentHelp("How the task went.", valueName: "outcome"))
        var outcome: VerdictArgument

        @Option(help: ArgumentHelp("The folder to write.", valueName: "folder"))
        var to: String?

        @OptionGroup var output: OutputOptions<TrajectoryEntry>

        func validate() throws {
            guard TrajectoryTask.isID(taskID) else {
                throw ValidationError("--task-id is 1 to 128 letters, digits, dots, underscores and hyphens.")
            }
            guard !task.isEmpty, task.utf8.count <= TrajectoryTask.maximumInstruction else {
                throw ValidationError("--task is 1 to \(TrajectoryTask.maximumInstruction) bytes.")
            }
        }

        func run() async throws {
            let service = makeService()
            let folder = try TrajectoryCommand.folder(to ?? recording.description, default: "")
            let entry = try await TrajectoryCapture(recordings: service, audit: service, files: HostFiles()).capture(
                recording,
                as: TrajectoryEntryDraft(
                    id: "\(taskID)-\(recording)", task: TrajectoryTask(id: taskID, instruction: task),
                    outcome: TrajectoryOutcome(result: outcome.verdict)),
                to: folder, editions: service)
            if output.json {
                try output.printJSON(entry)
                return
            }
            printNow(
                "Wrote \(recording) to \(folder): \(entry.steps) steps, \(entry.eventCount) inputs, "
                    + "\(entry.files.count) files.")
            for problem in entry.problems {
                printNow("Problem: \(problem)")
            }
        }
    }

    struct VerdictArgument: ExpressibleByArgument {
        var verdict: TrajectoryVerdict

        init?(argument: String) {
            guard let verdict = TrajectoryVerdict(rawValue: argument) else { return nil }
            self.verdict = verdict
        }

        static var allValueStrings: [String] { TrajectoryVerdict.allCases.map(\.rawValue) }
    }

    // New or empty; made only after the edition check, by the command or its use case.
    static func folder(_ named: String?, default prefix: String) throws -> String {
        let stamp = Date.now.formatted(.iso8601).replacing(":", with: "").replacing("T", with: "-").replacing(
            "Z", with: "")
        let path = VirtualMachineCommand.Copy.absolute(named ?? prefix + "-" + stamp)
        var isFolder: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) {
            guard isFolder.boolValue, (try FileManager.default.contentsOfDirectory(atPath: path)).isEmpty else {
                throw ValidationError("\(path) is not a new or empty folder.")
            }
        }
        return path
    }
}
