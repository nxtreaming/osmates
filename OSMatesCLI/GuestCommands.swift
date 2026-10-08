import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesXPC

extension VirtualMachineCommand {
    struct Exec: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Run a program in a machine's guest.",
            discussion: """
                Put the program after --, so that its options stay its own: osmates vm exec dev -- ls -l /etc. \
                The guest agent runs it with the arguments as given; no shell interprets them. Run a shell for \
                pipes and variables: osmates vm exec dev -- sh -c 'ls | wc -l'. Its output streams to this \
                command's as it comes, --stdin streams this command's input to it, and Control-C interrupts it. This \
                command exits with the program's exit status, 128 plus the signal that ended it, or 124 when it ran \
                out of time. --detach runs it as a job instead; follow that with `osmates job`.
                """
        )

        @Argument(help: "The machine's identifier or name.")
        var machine: String

        @Option(help: "The guest account to run as; root by default. Windows runs programs as LocalSystem.")
        var user: String?

        @Option(
            name: .customLong("workdir"),
            help: "The working directory; the account's home, or C:\\ in Windows, by default.")
        var workingDirectory: String?

        @Option(
            name: .customLong("env"),
            help: ArgumentHelp("Add a variable to the program's environment.", valueName: "name=value"))
        var environment: [String] = []

        @Option(help: "Seconds the program may run before it is killed; no limit by default.")
        var timeout: Int?

        @Flag(
            name: [.customShort("i"), .customLong("stdin")], help: "Pass this command's standard input to the program.")
        var passesInput = false

        @Flag(help: "Run it as a job and print the job's id.")
        var detach = false

        @OptionGroup var output: OutputOptions

        @Argument(help: "The program and its arguments, after --.")
        var arguments: [String] = []

        func run() async throws {
            guard !arguments.isEmpty else { throw ValidationError("Name the program to run after --.") }
            var variables: [String: String] = [:]
            for entry in environment {
                guard let separator = entry.firstIndex(of: "=") else {
                    throw ValidationError("\"\(entry)\" is not name=value.")
                }
                variables[String(entry[..<separator])] = String(entry[entry.index(after: separator)...])
            }
            let request = GuestProcessRequest(
                arguments, environment: variables, workingDirectory: workingDirectory, user: user,
                takesInput: passesInput, timeout: timeout.map { .seconds($0) })
            let service = makeService()
            let target = try await runningMachine(machine, in: service)
            if detach {
                let input = passesInput ? try FileHandle.standardInput.readToEnd() ?? Data() : nil
                let job = try await service.startJob(.execute(machine: target.name, process: request, input: input))
                if output.json {
                    try output.printJSON(job)
                } else {
                    print("Started job \(job.id): \(job.summary).")
                }
                return
            }
            if output.json {
                let command = GuestCommand(
                    arguments, environment: variables, workingDirectory: workingDirectory, user: user,
                    standardInput: passesInput ? try FileHandle.standardInput.readToEnd() ?? Data() : nil,
                    timeout: .seconds(timeout ?? Int(GuestCommand.maximumTimeout.components.seconds)),
                    outputLimit: GuestCommand.maximumOutputLimit)
                try output.printJSON(try await service.run(command, in: target.id))
                return
            }
            let exit = try await stream(request, in: target.id, service: service)
            if exit.timedOut {
                printError("osmates: the program was killed after \(timeout ?? 0) seconds.")
            }
            let code = processExitCode(exit)
            if code != 0 { throw ExitCode(code) }
        }

        // Output streams as the program writes it, and input goes to it no faster than it reads.
        private func stream(_ request: GuestProcessRequest, in id: VirtualMachineID, service: XPCVirtualMachineService)
            async throws
            -> GuestProcessState
        {
            let channel = ServiceProcessChannel(
                service: service, process: try await service.startProcess(request, in: id))
            let interrupt = onInterrupt {
                Task { try? await channel.signal(.interrupt) }
            }
            defer { interrupt.cancel() }
            do {
                async let feeding: Void = feedInput(to: channel)
                async let errors: Void = channel.receiveOutput(.standardError) { FileHandle.standardError.write($0) }
                try await channel.receiveOutput(.standardOutput) { FileHandle.standardOutput.write($0) }
                try await errors
                try await feeding
                let exit = try await channel.waitForExit()
                try? await channel.release()
                return exit
            } catch {
                try? await channel.signal(.kill)
                try? await channel.release()
                throw error
            }
        }

        private func feedInput(to channel: ServiceProcessChannel) async throws {
            guard passesInput else { return }
            try await channel.sendInput { try await StandardInput.read() }
        }
    }

    struct Copy: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Copy a file or a folder into or out of a machine's guest.",
            discussion: """
                Name the guest side as <machine>:<absolute path>, as scp does: osmates vm copy notes.txt \
                dev:/home/dat/ or osmates vm copy dev:/var/log . In Windows the path starts with its drive: \
                win:C:\\Users\\Public\\ . A destination that ends with a slash, or is a folder, receives the item under \
                its own name. Folders move as tar streams. Files are checked by their SHA-256 at the other end. What \
                is copied into a Linux or macOS guest belongs to root unless --owner names another account.
                """
        )

        @Argument(help: "What to copy: a local path, or <machine>:<path>.")
        var source: String

        @Argument(help: "Where to copy it: a local path or folder, or <machine>:<path>.")
        var destination: String

        @Option(help: "The guest account that owns what is copied into the guest.")
        var owner: String?

        func run() async throws {
            let transfer: FileTransfer
            switch (GuestLocation(source), GuestLocation(destination)) {
            case (nil, let guest?):
                transfer = FileTransfer(
                    machine: guest.machine, direction: .push,
                    paths: FileCopy(host: Self.absolute(source), guest: guest.path),
                    owner: owner)
            case (let guest?, nil):
                var host = Self.absolute(destination)
                if destination.hasSuffix("/") { host += "/" }
                transfer = FileTransfer(
                    machine: guest.machine, direction: .pull, paths: FileCopy(host: host, guest: guest.path))
            case (nil, nil):
                throw ValidationError("Name the guest side as <machine>:<path>.")
            case (_?, _?):
                throw ValidationError("Copy between two guests through this Mac.")
            }
            let service = makeService()
            let job = try await service.startJob(.transfer(transfer))
            guard case .transfer(let copied) = try result(of: try await follow(job, in: service)) else { return }
            print("Copied \(copied.bytes) bytes to \(copied.destination). \(copied.verification)")
            if copied.verification.status == .failed { throw ExitCode.failure }
        }

        // osmatesd copies, from its own working directory.
        static func absolute(_ path: String) -> String {
            URL(filePath: (path as NSString).expandingTildeInPath, relativeTo: .currentDirectory()).standardizedFileURL
                .path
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
