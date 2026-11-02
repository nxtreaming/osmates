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
        version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
        subcommands: [
            StatusCommand.self, VirtualMachineCommand.self, SnapshotCommand.self, JobCommand.self, RunCommand.self,
            WorkspaceCommand.self, SSHCommand.self, SSHConfigCommand.self, SSHProxyCommand.self, MCPCommand.self,
            AgentCommand.self, AgentsCommand.self, AuditCommand.self, RecordingsCommand.self,
            DiagnosticsCommand.self, BackupsCommand.self, APIReferenceCommand.self,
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
        if case .otherBuild(let daemon) = error as? ServiceError {
            return await CommandBuild.failure(meeting: daemon, runsAProgram: false)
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

// Prints a job's progress to standard error until it ends; Control-C cancels it, and the command exits 130 (ADR-0031).
func follow(_ job: JobStatus, in service: XPCVirtualMachineService, quiet: Bool = false) async throws -> JobStatus {
    let id = job.id
    let interrupted = Mutex(false)
    let interrupt = onInterrupt {
        interrupted.withLock { $0 = true }
        Task { try? await service.cancelJob(id) }
    }
    defer { interrupt.cancel() }
    var status = job
    var shown: String?
    while !status.state.isFinal {
        status = try await service.job(id, waiting: .seconds(30))
        if !quiet, let progress = status.progress {
            let line =
                progress.message.description + (progress.fraction.map { String(format: " (%.0f%%)", $0 * 100) } ?? "")
            if line != shown {
                printError(line)
                shown = line
            }
        }
    }
    if status.state == .cancelled, interrupted.withLock({ $0 }) {
        throw CommandLineFailure.interrupted(ServiceError.jobCancelled(id).explanation)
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

// Writes a job's output streams to this command's as they come, until both end.
func stream(_ job: JobID, from service: XPCVirtualMachineService) async throws {
    async let errors: Void = copy(.standardError, of: job, from: service, to: .standardError)
    try await copy(.standardOutput, of: job, from: service, to: .standardOutput)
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
        case .explained(let explanation), .ownFailure(let explanation): throw CommandLineFailure.ownFailure(explanation)
        case .refused: throw CommandLineFailure.ownFailure(failure.explanation)
        case .interrupted, .checkFailed, .otherBuild: throw failure
        }
    } catch {
        throw CommandLineFailure.ownFailure(Explanation(error))
    }
}
