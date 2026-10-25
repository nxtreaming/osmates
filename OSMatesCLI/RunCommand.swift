import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesDomain

struct RunCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Run a program in a throwaway clone of a machine.",
        discussion: """
            Clones the machine, or the snapshot that --snapshot names, starts the clone, copies --copy-in files in, \
            runs the program, copies --copy-out files out whether it succeeded or not, and deletes the clone whatever \
            happens. With --desktop, a clone at its login screen is signed in first with the source's password. The \
            source machine does not change. The program's output streams here as it comes. A clone that boots slowly \
            is waited for while it writes to its disks, up to 10 minutes, and a program whose guest agent does not \
            answer is followed as `vm exec` follows one. This command exits with the program's exit status, 128 plus \
            the signal that ended it, 124 when it ran out of time, and 125 when the run failed, with the reason. \
            Control-C stops it and deletes the clone.
            """
    )

    @Argument(help: "The machine to clone.")
    var machine: String

    @Option(help: "A snapshot of the machine to clone instead of its current state.")
    var snapshot: String?

    @Option(
        name: .customLong("copy-in"),
        help: ArgumentHelp("Copy a local file or folder into the clone first.", valueName: "local:guest"))
    var copiesIn: [String] = []

    @Option(
        name: .customLong("copy-out"),
        help: ArgumentHelp("Copy a file or folder out of the clone afterwards.", valueName: "guest:local"))
    var copiesOut: [String] = []

    @OptionGroup var program: ProgramOptions

    @Argument(help: "The program and its arguments, after --.")
    var arguments: [String] = []

    func run() async throws {
        guard !arguments.isEmpty else { throw ValidationError("Name the program to run after --.") }
        let request = RunRequest(
            source: machine, snapshot: snapshot, process: try program.request(arguments),
            copiesIn: try copiesIn.map { try Self.copy($0, guestFirst: false) },
            copiesOut: try copiesOut.map { try Self.copy($0, guestFirst: true) })
        try await exitingOnOwnFailure {
            let service = makeService()
            let job = try await service.startJob(.run(request))
            async let output: Void = stream(job.id, from: service)
            let status = try await follow(job, in: service)
            try await output
            guard case .run(let run) = try result(of: status, failing: ownFailure) else { return }
            for copied in run.copiedOut {
                printError("Copied \(copied.bytes) bytes to \(copied.destination). \(copied.verification)")
            }
            // Once, after the command's own output (ADR-0078).
            if let warning = run.readiness?.warning {
                printError(warning)
            }
            let code = processExitCode(run.exit)
            if code != 0 { throw ExitCode(code) }
        }
    }

    // local:guest or guest:local; the guest side is the part a Windows drive letter cannot split.
    static func copy(_ text: String, guestFirst: Bool) throws -> FileCopy {
        let parts = text.split(separator: ":", maxSplits: guestFirst ? .max : 1, omittingEmptySubsequences: false)
        let local: String
        let guest: String
        if guestFirst {
            guard parts.count >= 2 else { throw ValidationError("\"\(text)\" is not guest:local.") }
            local = String(parts[parts.count - 1])
            guest = parts.dropLast().joined(separator: ":")
        } else {
            guard parts.count == 2 else { throw ValidationError("\"\(text)\" is not local:guest.") }
            local = String(parts[0])
            guest = String(parts[1])
        }
        return FileCopy(host: VirtualMachineCommand.Copy.absolute(local), guest: guest)
    }
}
