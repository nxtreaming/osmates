import ArgumentParser
import Darwin
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesXPC
import Synchronization

// CI jobs, each in a throwaway clone: GitHub Actions runner pools that osmatesd keeps filled, and the stages GitLab
// Runner's custom executor calls (ADR-0184).
struct RunnerCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "runner",
        abstract: "Run GitHub Actions and GitLab CI jobs, each in a throwaway clone of a machine or a template.",
        discussion: """
            A GitHub runner pool keeps its slots filled: each slot is a clone in which GitHub's runner takes one job, \
            then the clone and the runner are deleted, whether the job passed, failed or was cancelled. The machine \
            or template has GitHub's runner unpacked in actions-runner in its account's home folder, or in \
            C:\\actions-runner in Windows. The credential holds a GitHub token that may manage the repository's or \
            organization's self-hosted runners, and goes to api.github.com in the Authorization header after \
            "Bearer ". A Mac runs two macOS clones at once, whatever the pools. GitLab Runner calls `osmates runner \
            gitlab` for each stage of a custom executor. CI runners need OSMates Pro.
            """,
        subcommands: [List.self, Add.self, Remove.self, GitLab.self],
        defaultSubcommand: List.self)

    struct List: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "List the GitHub runner pools and what each slot does.")

        @OptionGroup var output: OutputOptions<[CIRunnerPoolStatus]>

        func run() async throws {
            let pools = try await makeService().ciRunners()
            if output.json {
                try output.printJSON(pools)
                return
            }
            guard !pools.isEmpty else {
                print("No runner pool yet. Add one with `osmates runner add <name>`.")
                return
            }
            for status in pools {
                for line in RunnerCommand.describe(status) {
                    print(line)
                }
            }
        }
    }

    struct Add: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Add a GitHub runner pool, whose slots fill at once.",
            discussion: """
                Each runner has the labels self-hosted, its system (Linux, macOS or Windows) and ARM64, and those \
                --label adds. --github takes owner/repository for a repository's runners, or an organization's name. \
                The token needs the Administration permission of the repository, or Self-hosted runners of the \
                organization, with write access. A macOS pool has at most 2 slots.
                """)

        @Argument(help: "The pool's name: lowercase letters, digits and hyphens.")
        var name: String

        @Option(help: "The machine or template each slot clones.")
        var from: String

        @Option(help: ArgumentHelp("The repository, as owner/repository, or the organization.", valueName: "scope"))
        var github: String

        @Option(help: "The credential that holds the GitHub token.")
        var credential: String

        @Option(help: "How many clones run at once.")
        var slots = 1

        @Option(name: .customLong("label"), help: "A label of the pool's runners; repeat for more.")
        var labels: [String] = []

        @Option(help: "The runner group's id; 1 is the default group.")
        var group = CIRunnerPool.defaultGroup

        @Option(help: "GitHub's API, such as https://<host>/api/v3 for GitHub Enterprise Server.")
        var api = CIRunnerPool.defaultAPI.absoluteString

        @Option(help: "Where GitHub's runner is unpacked in the guest.")
        var runnerFolder: String?

        @Flag(help: "Run the runner as the user signed in at the screen, for jobs that need the desktop.")
        var desktop = false

        @OptionGroup var output: OutputOptions<CIRunnerPoolStatus>

        func validate() throws {
            _ = try pool()
        }

        func pool() throws -> CIRunnerPool {
            do {
                guard let url = URL(string: api) else { throw CIRunnerError.invalidAPI(api) }
                let pool = CIRunnerPool(
                    name: name, source: from, slots: slots, github: try GitHubRunnerScope(parsing: github), api: url,
                    credential: credential, labels: labels, runnerGroup: group, runnerFolder: runnerFolder,
                    onDesktop: desktop)
                try pool.validate()
                return pool
            } catch let error as CIRunnerError {
                throw ValidationError(error.description)
            }
        }

        func run() async throws {
            let status = try await makeService().addCIRunner(try pool())
            if output.json {
                try output.printJSON(status)
                return
            }
            print("Added runner pool \(status.pool.name). Its slots fill now; follow them with `osmates runner list`.")
        }
    }

    struct Remove: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Remove a GitHub runner pool, once its clones and runners are deleted.",
            discussion: "A job that runs in one of its clones is cancelled, and GitHub marks it failed.")

        @Argument(help: "The pool's name.")
        var name: String

        @OptionGroup var output: OutputOptions<CIRunnerPoolStatus>

        func run() async throws {
            let status = try await makeService().removeCIRunner(named: name)
            if output.json {
                try output.printJSON(status)
                return
            }
            print("Removed runner pool \(status.pool.name).")
        }
    }

    static func describe(_ status: CIRunnerPoolStatus) -> [String] {
        let pool = status.pool
        let slots = pool.slots == 1 ? "1 slot" : "\(pool.slots) slots"
        let runs = status.runsEnded == 1 ? "1 run ended" : "\(status.runsEnded) runs ended"
        var lines = ["\(pool.name): \(pool.github) from \(pool.source), \(slots), \(runs)"]
        for slot in status.slots {
            var line = "  slot \(slot.index + 1): \(slot.phase.rawValue)"
            if let clone = slot.clone { line += " in \(clone)" }
            if let runner = slot.runner { line += ", runner \(runner)" }
            if let detail = slot.detail { line += ". \(detail)" }
            lines.append(line)
        }
        if let failure = status.lastFailure {
            lines.append("  Last failure, \(failure.at.formatted(.iso8601)): \(failure.text)")
        }
        return lines
    }
}

// The shell a GitLab job's scripts are written for, as --shell takes it.
struct ShellArgument: ExpressibleByArgument {
    var shell: GitLabShell

    init?(argument: String) {
        guard let shell = GitLabShell(rawValue: argument) else { return nil }
        self.shell = shell
    }

    static var allValueStrings: [String] { GitLabShell.allCases.map(\.rawValue) }
}

extension RunnerCommand {
    // The four programs of GitLab Runner's custom executor (docs.gitlab.com/runner/executors/custom). They speak
    // GitLab Runner's protocol, not `--json`: config prints its JSON, and every stage exits with the statuses GitLab
    // Runner gives in BUILD_FAILURE_EXIT_CODE and SYSTEM_FAILURE_EXIT_CODE.
    struct GitLab: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "gitlab",
            abstract: "The stages of GitLab Runner's custom executor, each job in a throwaway clone.",
            discussion: """
                In GitLab Runner's config.toml, set executor = "custom", then config_exec, prepare_exec, run_exec \
                and cleanup_exec to this program's path, with config_args = ["runner", "gitlab", "config", "--from", \
                "<machine>"] and the stage's name for the others. The clone stops, and is deleted, if GitLab Runner \
                ends before cleanup. Its scripts run in bash in Linux and macOS, and in PowerShell 7 in Windows. The \
                machine or template needs git, and gitlab-runner on its PATH for artifacts and caches.
                """,
            subcommands: [Config.self, Prepare.self, Run.self, Cleanup.self])

        struct Config: AsyncParsableCommand, CommandExitStatuses {
            static let exitStatuses: [ExitStatus] = [.gitLabRunner]

            static let configuration = CommandConfiguration(
                abstract: "Print the job's folders, clone and shell, as GitLab Runner's config stage reads them.")

            @Option(help: "The machine or template each job clones.")
            var from: String

            @Option(help: "The shell the job's scripts are written for: bash, pwsh or powershell.")
            var shell: ShellArgument?

            func run() async throws {
                let environment = ProcessInfo.processInfo.environment
                try await GitLab.stage(environment) {
                    let config = try await GitLab.executor().config(
                        source: from, shell: shell?.shell, environment: environment)
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                    FileHandle.standardOutput.write(try encoder.encode(config) + Data("\n".utf8))
                }
            }
        }

        struct Prepare: AsyncParsableCommand, CommandExitStatuses {
            static let exitStatuses: [ExitStatus] = [.gitLabRunner]

            static let configuration = CommandConfiguration(
                abstract: "Clone the machine for the job and start it, as GitLab Runner's prepare stage.")

            func run() async throws {
                let environment = ProcessInfo.processInfo.environment
                // GitLab Runner runs the stage itself, so the clone ends with GitLab Runner.
                let owner = getppid()
                try await GitLab.stage(environment) {
                    try await GitLab.executor().prepare(environment: environment, owner: owner) { printNow($0) }
                }
            }
        }

        struct Run: AsyncParsableCommand, CommandExitStatuses {
            static let exitStatuses: [ExitStatus] = [.gitLabRunner, .signal]

            static let configuration = CommandConfiguration(
                abstract: "Run one of the job's scripts in its clone, as GitLab Runner's run stage.",
                discussion: """
                    The script goes to the shell's standard input in the guest, and its output comes back as it is \
                    written. SIGTERM, which GitLab Runner sends to cancel the job, kills it.
                    """)

            @Argument(help: "The script GitLab Runner wrote.")
            var script: String

            @Argument(help: "The stage's name, such as build_script.")
            var stageName: String

            static let longestScript = 64 << 20

            func run() async throws {
                let environment = ProcessInfo.processInfo.environment
                let failure = GitLabExecutor.systemFailure(in: environment)
                let contents: Data
                do {
                    let handle = try FileHandle(forReadingFrom: URL(filePath: script))
                    defer { try? handle.close() }
                    contents = try handle.read(upToCount: Self.longestScript + 1) ?? Data()
                } catch {
                    printError("osmates: GitLab Runner's script \(script) could not be read: \(error)")
                    throw ExitCode(failure)
                }
                guard contents.count <= Self.longestScript else {
                    printError("osmates: GitLab Runner's script \(script) is past \(Self.longestScript >> 20) MiB.")
                    throw ExitCode(failure)
                }
                let stage = stageName
                let running = Task {
                    await GitLab.executor().run(script: contents, stage: stage, environment: environment) {
                        stream, data in
                        (stream == .standardError ? FileHandle.standardError : FileHandle.standardOutput).write(data)
                    }
                }
                let signal = SignalNumber()
                let cancelling = onFirstSignal(of: [SIGTERM, SIGINT]) { number in
                    signal.set(number)
                    running.cancel()
                }
                let outcome = await running.value
                for source in cancelling {
                    source.cancel()
                }
                if let number = signal.value {
                    OSMatesCommand.end(by: number)
                }
                switch outcome {
                case .succeeded:
                    return
                case .buildFailure(let status, let scriptStatus, let file):
                    if let file {
                        try? Data("\(scriptStatus)".utf8).write(to: URL(filePath: file))
                    }
                    throw ExitCode(status)
                case .systemFailure(let status, let reason):
                    printError("osmates: \(reason)")
                    throw ExitCode(status)
                }
            }
        }

        struct Cleanup: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Delete the job's clone, as GitLab Runner's cleanup stage, which runs after a failure too.")

            func run() async throws {
                printNow(await GitLab.executor().cleanup(environment: ProcessInfo.processInfo.environment))
            }
        }

        static func executor() -> GitLabExecutor {
            let service = makeService()
            return GitLabExecutor(
                machines: ServiceGitLabJobMachines(service: service), editions: service,
                version: OSMatesCommand.configuration.version)
        }

        // A stage that fails says why on standard error, and exits with GitLab Runner's status for a system failure,
        // which has GitLab Runner try the stage again.
        static func stage(_ environment: [String: String], _ body: () async throws -> Void) async throws {
            do {
                try await body()
            } catch {
                let (lines, _) = CommandLineRecovery.render(await OSMatesCommand.failure(of: error), json: false)
                lines.forEach(printError)
                throw ExitCode(GitLabExecutor.systemFailure(in: environment))
            }
        }
    }
}

// The signal that cancelled a stage, which it then ends by.
private final class SignalNumber: Sendable {
    private let number = Mutex<Int32?>(nil)

    var value: Int32? {
        number.withLock { $0 }
    }

    func set(_ value: Int32) {
        number.withLock { $0 = value }
    }
}
