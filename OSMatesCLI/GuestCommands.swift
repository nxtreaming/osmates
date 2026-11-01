import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesXPC

extension VirtualMachineCommand {
    struct Exec: AsyncParsableCommand, JSONCommand, CommandExitStatuses {
        // With --json it exits 0 once the program ended and its result is printed, which holds its status.
        static let exitStatuses: [ExitStatus] = [.program, .timedOut, .signal, .ownFailure]
        static let alternativeFlag: String? = "detach"

        static let configuration = CommandConfiguration(
            abstract: "Run a program in a machine's guest.",
            discussion: """
                Put the program after --, so that its options stay its own: osmates vm exec dev -- ls -l /etc. \
                The guest agent runs it with the arguments as given; no shell interprets them. Run a shell for \
                pipes and variables: osmates vm exec dev -- sh -c 'ls | wc -l'. Its output streams to this \
                command's as it comes, --stdin streams this command's input to it, and Control-C interrupts it, \
                or before it started cancels the start and exits 130. \
                A machine that is starting is waited for; while its guest agent does not answer, this command says \
                so every 30 seconds and waits up to a minute, and up to 90 seconds from the start for a guest that \
                writes to its disks before its agent first answers. A program is followed through a silent agent \
                for up to 10 minutes without an answer or a disk write, and an hour in all; then it is left running \
                and its PID named. This command exits with the program's exit status, 1 for one outside 0 to 255 \
                as a Windows program's can be, which --json gives whole, 128 plus the signal that ended it, 124 \
                when it ran out of time, and 125 when this command or the guest failed, with the reason; nothing is \
                killed then. --detach runs it as a job instead; follow that with `osmates job`.
                """
        )

        @Argument(help: "The machine's identifier or name.")
        var machine: String

        @OptionGroup var program: ProgramOptions

        @Flag(
            name: [.customShort("i"), .customLong("stdin")], help: "Pass this command's standard input to the program.")
        var passesInput = false

        @Flag(help: "Run it as a job and print the job's id.")
        var detach = false

        @OptionGroup var output: JSONOutput<GuestCommandResult, JobStatus>

        @Argument(help: "The program and its arguments, after --.")
        var arguments: [String] = []

        func validate() throws {
            guard !arguments.isEmpty else { throw ValidationError("Name the program to run after --.") }
        }

        func run() async throws {
            let request = try program.request(arguments, takesInput: passesInput)
            try await exitingOnOwnFailure {
                let service = makeService()
                let target = try await runningMachine(machine, in: service)
                if detach {
                    let input = passesInput ? try FileHandle.standardInput.readToEnd() ?? Data() : nil
                    let job = try await service.startJob(
                        .execute(machine: target.name, process: request, input: input))
                    if output.json {
                        try output.printJSON(alternative: job)
                    } else {
                        print("Started job \(job.id): \(job.summary).")
                    }
                    return
                }
                try await waitForAgent(of: target, in: service)
                if output.json {
                    let command = GuestCommand(
                        arguments, environment: request.environment, workingDirectory: request.workingDirectory,
                        user: request.user,
                        standardInput: passesInput ? try FileHandle.standardInput.readToEnd() ?? Data() : nil,
                        timeout: request.timeout ?? GuestCommand.maximumTimeout,
                        outputLimit: GuestCommand.maximumOutputLimit, runsOnDesktop: request.runsOnDesktop,
                        architecture: request.architecture)
                    let result = try await following(command.process, in: target, service: service) { channel in
                        try await channel.complete(input: command.standardInput, outputLimit: command.outputLimit)
                    }
                    try output.printJSON(result)
                    return
                }
                let exit = try await following(request, in: target, service: service) { channel in
                    try await stream(channel)
                }
                if exit.timedOut {
                    printError("osmates: the program was killed after \(program.timeout ?? 0) seconds.")
                }
                let code = ExitStatus.status(of: exit)
                if code != 0 { throw ExitCode(code) }
            }
        }

        // A starting machine, and an agent that does not answer yet, are waited for by `GuestWait.exec`.
        private func waitForAgent(of target: VirtualMachineStatus, in service: XPCVirtualMachineService) async throws {
            try await service.waitForGuest(
                target.id, rule: .exec, firstNote: .seconds(5), noteEvery: .seconds(30)
            ) { silence in
                guard let silence else { return }
                printError("osmates: waiting for \(target.name)'s guest agent: \(silence)")
            }
        }

        // The program is followed through a silent agent. Control-C cancels a start, which kills what it may have
        // started once the agent answers, and then interrupts the program. This command ends with the program, so it
        // asks for the release once (ADR-0071).
        private func following<Value: Sendable>(
            _ request: GuestProcessRequest, in target: VirtualMachineStatus, service: XPCVirtualMachineService,
            _ body: (FollowedProcess) async throws -> Value
        ) async throws -> Value {
            let starting = Task {
                try await service.startFollowing(request, in: target.id, machine: target.name) { silence in
                    if let silence {
                        printError("osmates: \(target.name)'s guest agent does not answer: \(silence)")
                    } else {
                        printError("osmates: \(target.name)'s guest agent answers again.")
                    }
                }
            }
            let cancelling = onInterrupt {
                printError(
                    "osmates: cancelling the start; what it may have started is killed once the guest agent answers. "
                        + "Control-C again leaves now.")
                starting.cancel()
            }
            let started = await starting.result
            cancelling.cancel()
            let channel: FollowedProcess
            do {
                channel = try started.get()
            } catch is CancellationError {
                throw CommandLineFailure.interrupted(Explanation(problem: "The program's start was cancelled."))
            }
            let interrupt = onInterrupt {
                Task { try? await channel.signal(.interrupt) }
            }
            defer { interrupt.cancel() }
            let value = try await body(channel)
            try? await channel.release()
            return value
        }

        // Output streams as the program writes it, and input goes to it no faster than it reads.
        private func stream(_ channel: FollowedProcess) async throws -> GuestProcessState {
            async let feeding: Void = feedInput(to: channel)
            async let errors: Void = channel.receiveOutput(.standardError) { FileHandle.standardError.write($0) }
            try await channel.receiveOutput(.standardOutput) { FileHandle.standardOutput.write($0) }
            try await errors
            try await feeding
            return try await channel.waitForExit()
        }

        private func feedInput(to channel: FollowedProcess) async throws {
            guard passesInput else { return }
            try await channel.sendInput { try await StandardInput.read() }
        }
    }

    struct Copy: AsyncParsableCommand, CommandExitStatuses {
        static let exitStatuses = [ExitStatus.checkFailed]

        static let configuration = CommandConfiguration(
            abstract: "Copy a file or a folder into or out of a machine's guest.",
            discussion: """
                Name the guest side as <machine>:<absolute path>, as scp does: osmates vm copy notes.txt \
                dev:/home/dat/ or osmates vm copy dev:/var/log . In Windows the path starts with its drive: \
                win:C:\\Users\\Public\\ . A destination that ends with a slash, or is a folder, receives the item under \
                its own name. Folders move as tar streams. Files are checked by their SHA-256 at the other end. What \
                is copied into a Linux or macOS guest belongs to root unless --owner names another account. What \
                arrives on the Mac is quarantined, as a download is: macOS checks an app or a script from it before \
                it first opens, and xattr -dr com.apple.quarantine <path> removes that, after chmod -R u+rwX <path> \
                where items are read-only.
                """
        )

        @Argument(help: "What to copy: a local path, or <machine>:<path>.")
        var source: String

        @Argument(help: "Where to copy it: a local path or folder, or <machine>:<path>.")
        var destination: String

        @Option(help: "The guest account that owns what is copied into the guest.")
        var owner: String?

        func validate() throws {
            _ = try Self.guestSide(source, destination)
        }

        func run() async throws {
            let (guest, intoGuest) = try Self.guestSide(source, destination)
            let transfer: FileTransfer
            if intoGuest {
                transfer = FileTransfer(
                    machine: guest.machine, direction: .push,
                    paths: FileCopy(host: Self.absolute(source), guest: guest.path), owner: owner)
            } else {
                var host = Self.absolute(destination)
                if destination.hasSuffix("/") { host += "/" }
                transfer = FileTransfer(
                    machine: guest.machine, direction: .pull, paths: FileCopy(host: host, guest: guest.path))
            }
            let service = makeService()
            let job = try await service.startJob(.transfer(transfer))
            guard case .transfer(let copied) = try result(of: try await follow(job, in: service)) else { return }
            print("Copied \(copied.bytes) bytes to \(copied.destination). \(copied.verification)")
            if copied.verification.status == .failed {
                throw CommandLineFailure.checkFailed(Explanation(problem: copied.verification.evidence))
            }
        }

        // Exactly one side is a guest's, and the copy goes into it when it is the destination.
        static func guestSide(_ source: String, _ destination: String) throws -> (GuestLocation, intoGuest: Bool) {
            switch (GuestLocation(source), GuestLocation(destination)) {
            case (nil, let guest?): (guest, true)
            case (let guest?, nil): (guest, false)
            case (nil, nil): throw ValidationError("Name the guest side as <machine>:<path>.")
            case (_?, _?): throw ValidationError("Copy between two guests through this Mac.")
            }
        }

        // osmatesd copies from its own working directory, and only along a path without a link on the way: realpath(3)
        // of what exists, then the names that do not yet (ADR-0077 point 6).
        static func absolute(_ path: String) -> String {
            let standardized = URL(
                filePath: (path as NSString).expandingTildeInPath, relativeTo: .currentDirectory()
            ).standardizedFileURL.path
            var existing = standardized
            var missing: [String] = []
            while existing != "/", !FileManager.default.fileExists(atPath: existing) {
                missing.insert((existing as NSString).lastPathComponent, at: 0)
                existing = (existing as NSString).deletingLastPathComponent
            }
            guard let resolved = realpath(existing, nil) else { return standardized }
            defer { free(resolved) }
            return missing.reduce(String(cString: resolved)) { ($0 as NSString).appendingPathComponent($1) }
        }
    }
}

// Like scp: a colon names a guest only when no slash comes before it.
struct GuestLocation {
    var machine: String
    var path: String

    init?(_ text: String) {
        guard let colon = text.firstIndex(of: ":"), !text[..<colon].contains("/"), colon != text.startIndex else {
            return nil
        }
        machine = String(text[..<colon])
        path = String(text[text.index(after: colon)...])
    }
}

// Reads standard input on a thread of its own, so that a blocking read does not hold up the others.
enum StandardInput {
    private static let queue = DispatchQueue(label: "com.osmates.OSMates.standard-input")

    static func read() async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(
                    with: Result {
                        let data = try FileHandle.standardInput.read(upToCount: GuestProcessLimits.maximumChunk)
                        return data?.isEmpty == false ? data : nil
                    })
            }
        }
    }
}
