import ArgumentParser
import Darwin
import Dispatch
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesMCP
import OSMatesXPC
import Synchronization

// Entry point of `osmates`, the command-line client of `osmatesd`.
@main
struct OSMatesCommand: AsyncParsableCommand {
    // ArgumentParser answers --version before any command reaches osmatesd (ADR-0087).
    static let configuration = CommandConfiguration(
        commandName: "osmates",
        abstract: "Run and manage OSMates virtual machines.",
        version: Bundle.main.releaseVersion,
        subcommands: [
            StatusCommand.self, VirtualMachineCommand.self, SnapshotCommand.self, TemplateCommand.self, JobCommand.self,
            RunCommand.self, CodeCommand.self,
            MatrixCommand.self,
            RunnerCommand.self,
            WorkspaceCommand.self, SSHCommand.self, SSHConfigCommand.self, SSHProxyCommand.self, MCPCommand.self,
            AgentCommand.self, AgentsCommand.self, AuditCommand.self, RecordingsCommand.self,
            TrajectoryCommand.self,
            DiagnosticsCommand.self, BackupsCommand.self, AppSettingsCommand.self, RemoteCommand.self,
            CredentialCommand.self,
            AccountCommand.self,
            PolicyCommand.self,
            APIReferenceCommand.self,
        ]
    )

    // A parse error stays ArgumentParser's text and 64, and help its page and 0, even with --json; anything else is one
    // failure path (ADR-0130). An `osmates agent` command prints its tool's result and failure itself, and ends with
    // its status (ADR-0143).
    static func main() async {
        var command: any ParsableCommand
        do {
            command = try parseAsRoot()
        } catch {
            exit(withError: error)
        }
        let json = (command as? any JSONCommand)?.printsJSON ?? (command as? any AgentToolCommand)?.printsJSON ?? false
        do {
            guard CommandBuild.own.build != nil else { throw CommandBuild.updated }
            if var asynchronous = command as? any AsyncParsableCommand {
                try await asynchronous.run()
            } else {
                try command.run()
            }
        } catch let code as ExitCode {
            Foundation.exit(code.rawValue)
        } catch let error where exitCode(for: error).isSuccess {
            // help and --help parse to ArgumentParser's HelpCommand, whose run() throws its help request.
            exit(withError: error)
        } catch {
            let failure = await failure(of: error)
            if command is any AgentToolCommand {
                let output = AgentToolRun.failure(failure.explanation, json: json)
                output.standardError.forEach(printError)
                Foundation.exit(failure.status)
            }
            let (lines, status) = CommandLineRecovery.render(failure, json: json)
            lines.forEach(printError)
            if case .interrupted = failure {
                end(by: SIGINT)
            }
            Foundation.exit(status)
        }
    }

    // Ends by the signal that cancelled the command, so that its parent sees which one: a shell goes on after
    // Control-C unless the command died of SIGINT (bash(1), SIGNALS). raise(3) signals this thread, which may be a
    // pool thread that blocks it.
    static func end(by number: Int32) {
        fflush(nil)
        signal(number, SIG_DFL)
        var signals = sigset_t()
        sigemptyset(&signals)
        sigaddset(&signals, number)
        pthread_sigmask(SIG_UNBLOCK, &signals, nil)
        raise(number)
    }

    static func failure(of error: any Error) async -> CommandLineFailure {
        if let failure = error as? CommandLineFailure {
            return failure
        }
        if let refusal = error as? ValidationError {
            return .refused(refusal.message)
        }
        if let error = error as? ServiceError {
            if case .otherBuild(let daemon) = error {
                return await CommandBuild.failure(meeting: daemon, runsAProgram: false)
            }
            let steps = CommandLineRecovery.steps(for: error)
            if !steps.isEmpty {
                return .withSteps(error.explanation, steps: steps)
            }
        }
        return .explained(Explanation(error))
    }
}

// The composition root of every command: the service, reached over XPC as the person, but for `osmates mcp`.
func makeService() -> XPCVirtualMachineService {
    XPCVirtualMachineService(connection: .commandLine(build: CommandBuild.signature))
}

// Runs `action` once on the first Control-C, instead of ending the command at once.
@discardableResult
func onInterrupt(_ action: @escaping @Sendable () -> Void) -> any DispatchSourceSignal {
    onFirstSignal(of: [SIGINT]) { _ in action() }[0]
}

// Runs `action` once on the first of `signals`; each then ends the command at once again.
func onFirstSignal(of signals: [Int32], _ action: @escaping @Sendable (Int32) -> Void) -> [any DispatchSourceSignal] {
    let sources = signals.map { number in
        signal(number, SIG_IGN)
        return DispatchSource.makeSignalSource(signal: number, queue: .main)
    }
    for (number, source) in zip(signals, sources) {
        source.setEventHandler {
            for (other, source) in zip(signals, sources) {
                source.cancel()
                signal(other, SIG_DFL)
            }
            action(number)
        }
        source.activate()
    }
    return sources
}

// Written at once: print buffers until exit when the output is not a terminal.
func printNow(_ message: String, to handle: FileHandle = .standardOutput) {
    handle.write(Data((message + "\n").utf8))
}

func printError(_ message: String) {
    printNow(message, to: .standardError)
}

// Control-C pressed before osmatesd gave the job's id cancels the job once it does.
final class JobInterrupt: Sendable {
    private final class Pressed: Sendable {
        let state = Mutex<(pressed: Bool, job: JobID?)>((false, nil))
    }

    private let pressed: Pressed
    private let source: any DispatchSourceSignal
    private let service: XPCVirtualMachineService

    init(_ service: XPCVirtualMachineService) {
        let pressed = Pressed()
        self.pressed = pressed
        self.service = service
        source = onInterrupt {
            let job = pressed.state.withLock { state in
                state.pressed = true
                return state.job
            }
            if let job {
                Task { try? await service.cancelJob(job) }
            }
        }
    }

    var wasPressed: Bool { pressed.state.withLock(\.pressed) }

    func started(_ job: JobID) async {
        let early = pressed.state.withLock { state in
            state.job = job
            return state.pressed
        }
        if early {
            try? await service.cancelJob(job)
        }
    }

    func end() {
        source.cancel()
    }
}

// Prints a job's progress to standard error until it ends; Control-C cancels it, and the command exits 130 (ADR-0031).
func follow(
    _ job: JobStatus, in service: XPCVirtualMachineService, quiet: Bool = false, interrupt: JobInterrupt? = nil
) async throws -> JobStatus {
    let own = interrupt == nil ? JobInterrupt(service) : nil
    defer { own?.end() }
    let interrupt = interrupt ?? own
    await interrupt?.started(job.id)
    let status = try await CommandLineJobFollower.follow(job, in: service) { line in
        if !quiet {
            printError(line)
        }
    }
    if status.state == .cancelled, interrupt?.wasPressed == true {
        throw CommandLineFailure.interrupted(ServiceError.jobCancelled(job.id).explanation)
    }
    return status
}

// A job that did not succeed ends the command with its explanation; one cancelled elsewhere exits 1.
func result(of status: JobStatus) throws -> JobResult {
    switch status.state {
    case .succeeded:
        guard let result = status.result else {
            throw CommandLineFailure.explained(Explanation(problem: "Job \(status.id) has no result."))
        }
        return result
    case .cancelled:
        throw CommandLineFailure.explained(ServiceError.jobCancelled(status.id).explanation)
    case .failed, .running:
        throw CommandLineFailure.explained(
            status.failure?.explanation ?? Explanation(problem: "Job \(status.id) did not finish."))
    }
}

// Writes a job's output streams to this command's as they come, until both end; its standard output to `output`.
func stream(_ job: JobID, from service: XPCVirtualMachineService, output: FileHandle = .standardOutput) async throws {
    async let errors: Void = copy(.standardError, of: job, from: service, to: .standardError)
    try await copy(.standardOutput, of: job, from: service, to: output)
    try await errors
}

private func copy(
    _ stream: GuestOutputStream, of job: JobID, from service: XPCVirtualMachineService, to handle: FileHandle
) async throws {
    var offset: UInt64 = 0
    while true {
        let chunk = try await service.jobOutput(
            job, stream: stream, at: offset, length: GuestProcessLimits.maximumChunk, waiting: .seconds(30))
        handle.write(chunk.data)
        offset += UInt64(chunk.data.count)
        if chunk.isEnd { return }
    }
}

// The command's own failures exit 125, apart from the program's statuses; Control-C and updates keep theirs (ADR-0071).
func exitingOnOwnFailure(_ body: () async throws -> Void) async throws {
    do {
        try await body()
    } catch let error as ExitCode {
        throw error
    } catch let error as CleanExit {
        throw error
    } catch ServiceError.otherBuild(let daemon) {
        throw await CommandBuild.failure(meeting: daemon, runsAProgram: true)
    } catch let failure as CommandLineFailure {
        switch failure {
        case .explained(let explanation), .ownFailure(let explanation), .withSteps(let explanation, _):
            throw CommandLineFailure.ownFailure(explanation)
        case .refused: throw CommandLineFailure.ownFailure(failure.explanation)
        case .interrupted, .checkFailed, .otherBuild: throw failure
        }
    } catch {
        throw CommandLineFailure.ownFailure(Explanation(error))
    }
}
