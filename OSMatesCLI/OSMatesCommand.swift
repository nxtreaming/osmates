import ArgumentParser
import Darwin
import Dispatch
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesXPC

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
            AgentsCommand.self, LicenseCommand.self, AuditCommand.self, RecordingsCommand.self,
            DiagnosticsCommand.self, BackupsCommand.self,
        ]
    )

    // A command that meets osmatesd of another build, or that started while OSMates was replaced, says what to do
    // (ADR-0093 point 15, ADR-0127 point 6). osmatesd's failures print their explanation and exit by kind (ADR-0104).
    static func main() async {
        do {
            var command = try parseAsRoot()
            guard CommandBuild.own.build != nil else { throw CommandBuild.Updated() }
            if var asynchronous = command as? any AsyncParsableCommand {
                try await asynchronous.run()
            } else {
                try command.run()
            }
        } catch ServiceError.otherBuild(let daemon) {
            await CommandBuild.explain(daemon, use: CommandBuild.use).forEach(printError)
            Foundation.exit(
                CommandLineCopy.exitStatus(meeting: daemon, launchPath: CommandBuild.launchPath, runsAProgram: false))
        } catch let updated as CommandBuild.Updated {
            printError("osmates: \(updated)")
            Foundation.exit(CommandLineRecovery.temporary)
        } catch let error as ServiceError {
            Foundation.exit(explain(error.explanation))
        } catch let failure as ServiceFailure {
            Foundation.exit(explain(failure.explanation))
        } catch {
            exit(withError: error)
        }
    }
}

// The composition root of every command: the service, reached over XPC as the person, but for `osmates mcp`.
func makeService() -> XPCVirtualMachineService {
    XPCVirtualMachineService(connection: .commandLine(build: CommandBuild.signature))
}

// Runs `action` once on the first Control-C, instead of ending the command at once.
@discardableResult
func onInterrupt(_ action: @escaping @Sendable () -> Void) -> any DispatchSourceSignal {
    signal(SIGINT, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    source.setEventHandler {
        source.cancel()
        signal(SIGINT, SIG_DFL)
        action()
    }
    source.activate()
    return source
}

// Written at once: print buffers until exit when the output is not a terminal.
func printNow(_ message: String, to handle: FileHandle = .standardOutput) {
    handle.write(Data((message + "\n").utf8))
}

func printError(_ message: String) {
    printNow(message, to: .standardError)
}

@discardableResult
func explain(_ explanation: Explanation) -> Int32 {
    CommandLineRecovery.lines(for: explanation).forEach(printError)
    return CommandLineRecovery.exitStatus(for: explanation.kind)
}

// Follows a job to its end, printing each change of its progress to standard error, and cancels it on Control-C.
func follow(_ job: JobStatus, in service: XPCVirtualMachineService, quiet: Bool = false) async throws -> JobStatus {
    let id = job.id
    let interrupt = onInterrupt {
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
    return status
}

// A job that did not succeed ends the command with its explanation, and `failing`, or else its kind's status.
func result(of status: JobStatus, failing: Int32? = nil) throws -> JobResult {
    switch status.state {
    case .succeeded:
        guard let result = status.result else { throw ValidationError("Job \(status.id) has no result.") }
        return result
    case .cancelled:
        throw CleanExit.message("Job \(status.id) was cancelled.")
    case .failed, .running:
        let explained = explain(
            status.failure?.explanation ?? Explanation(problem: "Job \(status.id) did not finish."))
        throw ExitCode(failing ?? explained)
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

// 128 plus the signal that ended a program, 124 for one that ran out of time, as timeout(1) has it.
func processExitCode(_ exit: GuestProcessState) -> Int32 {
    if exit.timedOut { return 124 }
    if let signal = exit.signal { return 128 + signal }
    return exit.exitCode ?? 1
}

func exitingOnOwnFailure(_ body: () async throws -> Void) async throws {
    do {
        try await body()
    } catch let error as ExitCode {
        throw error
    } catch let error as CleanExit {
        throw error
    } catch ServiceError.otherBuild(let daemon) {
        guard CommandLineCopy.isOtherCopy(daemon, launchPath: CommandBuild.launchPath) else {
            throw ServiceError.otherBuild(daemon)
        }
        await CommandBuild.explain(daemon, use: CommandBuild.use).forEach(printError)
        throw ExitCode(
            CommandLineCopy.exitStatus(meeting: daemon, launchPath: CommandBuild.launchPath, runsAProgram: true))
    } catch let updated as CommandBuild.Updated {
        throw updated
    } catch {
        explain(Explanation(error))
        throw ExitCode(CommandLineRecovery.ownFailure)
    }
}
