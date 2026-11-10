import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesMCP

struct RunCommand: AsyncParsableCommand, CommandExitStatuses {
    static let exitStatuses: [ExitStatus] = [.program, .timedOut, .signal, .ownFailure]

    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Run a program in a throwaway clone of a machine.",
        discussion: """
            Clones the machine, or the snapshot that --snapshot names, starts the clone, copies --copy-in files in, \
            runs the program, copies --copy-out files out whether it succeeded or not, and deletes the clone whatever \
            happens; a clone the person took control of stays until they give it back, close its window or stop it. \
            --workspace copies a folder in as `osmates workspace push` does, before --copy-in, and takes its diff \
            after --copy-out, to --diff or OSMates' folder of diffs; a diff that fails keeps the clone, named here. \
            With --desktop, a clone at its login screen is signed in first with the source's password. The source \
            machine does not change. The program's output streams here as it comes. A clone that boots slowly is \
            waited for while it writes to its disks, up to 10 minutes, and a program whose guest agent does not answer \
            is followed as `vm exec` follows one. This command exits with the program's exit status, 1 for one \
            outside 0 to 255 as a Windows program's can be, 128 plus the signal that ended it, 124 when it ran out \
            of time, and 125 when the run failed, with the reason. Control-C stops it and deletes the clone; one the \
            person took control of stays, without its workspace. A macOS clone is refused while two macOS machines \
            run, and any clone while the two machines OSMates Free runs at once run, unless --queue has it wait for \
            one of them to stop. Without a machine the clone is of the template for agents: Debian without a \
            desktop, 2 CPUs, 1 GiB of memory and an 8 GiB disk. The first such run makes it, a minute or two more, \
            and `osmates template list` lists it.
            """
    )

    @Argument(help: "The machine to clone; the template for agents when left out.")
    var machine: String?

    @Option(help: "A snapshot of the machine to clone instead of its current state.")
    var snapshot: String?

    @Option(
        name: .customLong("copy-in"),
        help: ArgumentHelp("Copy a local file or folder into the clone first.", valueName: "local:guest"))
    var copiesIn: [String] = []

    @Option(
        name: .customLong("copy-out"),
        help: ArgumentHelp(
            """
            Copy a file or folder out of the clone afterwards. It arrives quarantined, as a download is: macOS checks \
            an app or a script from it before it first opens, and xattr -dr com.apple.quarantine <path> removes that, \
            after chmod -R u+rwX <path> where items are read-only.
            """, valueName: "guest:local"))
    var copiesOut: [String] = []

    @Option(help: ArgumentHelp("A folder of the Mac to work on in the clone.", valueName: "local[:guest]"))
    var workspace: String?

    @Option(help: ArgumentHelp("Where the workspace's patch goes.", valueName: "file"))
    var diff: String?

    @Flag(
        help: ArgumentHelp(
            "Wait for one of the machines that hold the places to stop instead of being refused: two macOS "
                + "machines, or OSMates Free's two machines."))
    var queue = false

    @OptionGroup var program: ProgramOptions

    @Argument(parsing: .postTerminator, help: "The program and its arguments, after --.")
    var arguments: [String] = []

    func validate() throws {
        guard !arguments.isEmpty else { throw ValidationError("Name the program to run after --.") }
        guard machine != nil || snapshot == nil else { throw ValidationError("--snapshot goes with a machine.") }
        guard diff == nil || workspace != nil else { throw ValidationError("--diff goes with --workspace.") }
        _ = try runRequest()
    }

    func runRequest() throws -> RunRequest {
        RunRequest(
            source: machine, snapshot: snapshot, process: try program.request(arguments),
            copiesIn: try copiesIn.map { try Self.copy($0, guestFirst: false) },
            copiesOut: try copiesOut.map { try Self.copy($0, guestFirst: true) },
            workspace: try workspace.map(Self.workspace), diffOutput: diff.map(VirtualMachineCommand.Copy.absolute),
            queue: queue)
    }

    func run() async throws {
        let request = try runRequest()
        try await exitingOnOwnFailure {
            let service = makeService()
            let job = try await service.startJob(.run(request))
            async let output: Void = stream(job.id, from: service)
            let status = try await follow(job, in: service)
            try await output
            guard case .run(let run) = try result(of: status) else { return }
            for copied in run.copiedOut {
                printError("Copied \(copied.bytes) bytes to \(copied.destination). \(copied.verification)")
            }
            if let diff = run.workspace {
                printError(VirtualMachineToolbox.describe(diff).description)
            }
            // Once, after the command's own output (ADR-0078).
            if let warning = run.readiness?.warning {
                printError(warning.description)
            }
            let code = ExitStatus.status(of: run.exit)
            if code != 0 { throw ExitCode(code) }
        }
    }

    // local or local:guest, split at the first colon after the folder, so a Windows guest path keeps its drive.
    static func workspace(_ text: String) throws -> WorkspaceRequest {
        guard let separator = text.firstIndex(of: ":") else {
            return WorkspaceRequest(folder: VirtualMachineCommand.Copy.absolute(text))
        }
        let folder = String(text[..<separator])
        let guest = String(text[text.index(after: separator)...])
        guard !folder.isEmpty, !guest.isEmpty else { throw ValidationError("\"\(text)\" is not local[:guest].") }
        return WorkspaceRequest(folder: VirtualMachineCommand.Copy.absolute(folder), guestPath: guest)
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
