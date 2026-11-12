import Foundation
import OSMatesDomain

// GitLab Runner's custom executor on a throwaway clone per job: config names the clone and the job's folders, prepare
// clones and starts it, run feeds each of the job's scripts to its shell in the guest, and cleanup deletes it, as
// GitLab Runner calls it after a failure and a cancel too. The clone's owner is GitLab Runner's process, so osmatesd
// deletes it when GitLab Runner ends before cleanup, and a stopped one at its own next start (ADR-0033, ADR-0184).
public struct GitLabExecutor: Sendable {
    public static let driverName = "OSMates"

    private let machines: any GitLabJobMachines
    private let editions: any EditionSource
    private let version: String

    public init(machines: any GitLabJobMachines, editions: any EditionSource, version: String) {
        self.machines = machines
        self.editions = editions
        self.version = version
    }

    // The config stage: what GitLab Runner reads from its standard output.
    public func config(source: String, shell: GitLabShell?, environment: [String: String]) async throws
        -> GitLabExecutorConfig
    {
        let job = try Self.job(environment)
        let found = try await machines.source(named: source)
        let machine = GitLabJobMachine(
            source: source, clone: job.cloneName, system: found.system, user: found.user,
            shell: shell ?? .standard(for: found.system))
        return GitLabExecutorConfig(
            buildsDir: machine.buildsFolder, cacheDir: machine.cacheFolder, buildsDirIsShared: false,
            hostname: machine.clone, driver: .init(name: Self.driverName, version: version),
            jobEnv: machine.jobEnvironment, shell: machine.shell)
    }

    // The prepare stage. A clone left by an earlier try of this stage goes first.
    public func prepare(
        environment: [String: String], owner: Int32, progress: @escaping @Sendable (String) async -> Void
    ) async throws {
        try await editions.require(.ciRunners, .add)
        let machine = try Self.machine(environment)
        if try await machines.delete(machine.clone) {
            await progress("Deleted \(machine.clone), which an earlier try left.")
        }
        await progress("Cloning \(machine.source) as \(machine.clone).")
        try await machines.clone(machine.source, as: machine.clone, owner: owner)
        await progress("Starting \(machine.clone).")
        try await machines.start(machine.clone, progress: progress)
        await progress("\(machine.clone) is ready.")
    }

    // The run stage: one of the job's scripts, which GitLab Runner wrote for the config stage's shell. A failed script
    // is a build failure with its status in BUILD_EXIT_CODE_FILE; a failure of the Mac or the guest is a system one.
    public func run(
        script: Data, stage: String, environment: [String: String],
        output: @escaping @Sendable (GuestOutputStream, Data) async throws -> Void
    ) async -> GitLabStageOutcome {
        let job: GitLabJob
        let machine: GitLabJobMachine
        do {
            job = try Self.job(environment)
            machine = try Self.machine(environment)
        } catch {
            return .systemFailure(
                status: Self.systemFailure(in: environment), reason: ServiceError.text(of: error).description)
        }
        let process = GuestProcessRequest(
            machine.shell.program, workingDirectory: machine.home, user: machine.scriptUser, takesInput: true)
        let exit: GuestProcessState
        do {
            exit = try await machines.run(process, input: script, in: machine.clone, output: output)
        } catch {
            return .systemFailure(
                status: job.systemFailure,
                reason: "\(stage) could not run in \(machine.clone): \(ServiceError.text(of: error))")
        }
        if exit.exitCode == 0, exit.signal == nil, !exit.timedOut {
            return .succeeded
        }
        return .buildFailure(
            status: job.buildFailure, scriptStatus: Self.scriptStatus(of: exit), file: job.buildExitCodeFile)
    }

    // The cleanup stage, whose result GitLab Runner only logs.
    public func cleanup(environment: [String: String]) async -> String {
        let machine: GitLabJobMachine
        do {
            machine = try Self.machine(environment)
        } catch {
            return "Nothing to delete: \(ServiceError.text(of: error))"
        }
        do {
            return try await machines.delete(machine.clone)
                ? "Deleted \(machine.clone)." : "\(machine.clone) was gone already."
        } catch {
            return "\(machine.clone) could not be deleted: \(ServiceError.text(of: error))"
        }
    }

    public static func systemFailure(in environment: [String: String]) -> Int32 {
        environment["SYSTEM_FAILURE_EXIT_CODE"].flatMap { Int32($0) }.flatMap { (1...255).contains($0) ? $0 : nil }
            ?? 1
    }

    private static func job(_ environment: [String: String]) throws -> GitLabJob {
        do {
            return try GitLabJob(environment: environment)
        } catch {
            throw ServiceError.invalidInput(error.description)
        }
    }

    private static func machine(_ environment: [String: String]) throws -> GitLabJobMachine {
        do {
            return try GitLabJobMachine(environment: environment)
        } catch {
            throw ServiceError.invalidInput(error.description)
        }
    }

    // A script's own status, as a shell reports one: 128 and the signal, or 124 when it ran out of time.
    static func scriptStatus(of exit: GuestProcessState) -> Int32 {
        if exit.timedOut { return 124 }
        if let signal = exit.signal { return 128 + signal }
        return exit.exitCode.map { (0...255).contains($0) ? $0 : 1 } ?? 1
    }
}

// How the run stage ends, in GitLab Runner's statuses.
public enum GitLabStageOutcome: Hashable, Sendable {
    case succeeded
    // `scriptStatus` goes in `file` when GitLab Runner named one.
    case buildFailure(status: Int32, scriptStatus: Int32, file: String?)
    case systemFailure(status: Int32, reason: String)

    public var status: Int32 {
        switch self {
        case .succeeded: 0
        case .buildFailure(let status, _, _), .systemFailure(let status, _): status
        }
    }
}
