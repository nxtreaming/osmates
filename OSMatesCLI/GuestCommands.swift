import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesDomain

extension VirtualMachineCommand {
    struct Exec: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Run a program in a machine's guest.",
            discussion: """
                Put the program after --, so that its options stay its own: osmates vm exec dev -- ls -l /etc. \
                The guest agent runs it with the arguments as given; no shell interprets them. Run a shell for \
                pipes and variables: osmates vm exec dev -- sh -c 'ls | wc -l'. The program's output is printed \
                as it wrote it, and this command exits with the program's exit status, 128 plus the signal that \
                ended it, or 124 when it ran out of time.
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

        @Option(help: "Seconds the program may run before it is killed.")
        var timeout = 60

        @Flag(name: .customLong("stdin"), help: "Pass this command's standard input to the program, up to 512 KiB.")
        var passesInput = false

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
            let command = GuestCommand(
                arguments,
                environment: variables,
                workingDirectory: workingDirectory,
                user: user,
                standardInput: passesInput ? try FileHandle.standardInput.readToEnd() ?? Data() : nil,
                timeout: .seconds(timeout),
                outputLimit: GuestCommand.maximumOutputLimit
            )
            let service = makeService()
            let result = try await service.run(command, in: try await runningMachine(machine, in: service).id)
            if output.json {
                try output.printJSON(result)
                return
            }
            FileHandle.standardOutput.write(result.standardOutput)
            FileHandle.standardError.write(result.standardError)
            if result.standardOutputTruncated || result.standardErrorTruncated {
                printError("osmates: the output was cut at \(GuestCommand.maximumOutputLimit / 1024) KiB per stream.")
            }
            if result.timedOut {
                printError("osmates: the program was killed after \(timeout) seconds.")
                throw ExitCode(124)
            }
            if let signal = result.signal {
                throw ExitCode(128 + signal)
            }
            if let code = result.exitCode, code != 0 {
                throw ExitCode(code)
            }
        }
    }

    struct Info: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Show what a machine's guest agent reports: its host name, system and addresses.")

        @Argument(help: "The machine's identifier or name.")
        var machine: String

        @OptionGroup var output: OutputOptions

        func run() async throws {
            let service = makeService()
            let info = try await service.guestInfo(of: try await runningMachine(machine, in: service).id)
            if output.json {
                try output.printJSON(info)
                return
            }
            print("\(info.hostname): \(info.operatingSystem), kernel \(info.kernel)")
            for address in info.addresses {
                print("\(address.address)  \(address.interface)")
            }
        }
    }

    struct Copy: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Copy a file into or out of a machine's guest.",
            discussion: """
                Name the guest side as <machine>:<absolute path>, as scp does: osmates vm copy notes.txt \
                dev:/home/dat/ or osmates vm copy dev:/var/log/syslog . In Windows the path starts with its drive: \
                win:C:\\Users\\Public\\ . A guest path that ends with a slash is a folder, and the file keeps its \
                name. A file copied into a Linux or macOS guest keeps its permissions and belongs to root unless \
                --owner names another account.
                """
        )

        @Argument(help: "The file to copy: a local path, or <machine>:<path>.")
        var source: String

        @Argument(help: "Where to copy it: a local path or folder, or <machine>:<path>.")
        var destination: String

        @Option(help: "The guest account that owns a file copied into the guest.")
        var owner: String?

        func run() async throws {
            let service = makeService()
            switch (GuestLocation(source), GuestLocation(destination)) {
            case (nil, let guest?):
                try await copyIn(from: URL(filePath: source), to: guest, service: service)
            case (let guest?, nil):
                try await copyOut(from: guest, to: URL(filePath: destination), service: service)
            case (nil, nil):
                throw ValidationError("Name the guest side as <machine>:<path>.")
            case (_?, _?):
                throw ValidationError("Copy between two guests through this Mac.")
            }
        }

        private func copyIn(from local: URL, to guest: GuestLocation, service: any VirtualMachineService)
            async throws
        {
            let attributes = try FileManager.default.attributesOfItem(atPath: local.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw ValidationError("\(local.path) is not a file.")
            }
            let mode = (attributes[.posixPermissions] as? NSNumber).map { UInt16(truncating: $0) & 0o7777 }
            let path = GuestFile.isFolder(guest.path) ? guest.path + local.lastPathComponent : guest.path
            let machine = try await runningMachine(guest.machine, in: service)
            let file = try FileHandle(forReadingFrom: local)
            defer { try? file.close() }
            var size = 0
            try await service.writeFile(path, mode: mode, owner: owner, in: machine.id) {
                let data = try file.read(upToCount: GuestFile.maximumChunk)
                size += data?.count ?? 0
                return data?.isEmpty == false ? data : nil
            }
            print("Copied \(size) bytes to \(machine.name):\(path).")
        }

        private func copyOut(from guest: GuestLocation, to local: URL, service: any VirtualMachineService)
            async throws
        {
            var isFolder: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: local.path, isDirectory: &isFolder)
            let target =
                exists && isFolder.boolValue ? local.appending(path: GuestFile.lastComponent(of: guest.path)) : local
            let machine = try await runningMachine(guest.machine, in: service)
            // The file appears under its own name only once it is complete.
            let partial = target.deletingLastPathComponent().appending(path: ".\(target.lastPathComponent).partial")
            guard FileManager.default.createFile(atPath: partial.path, contents: nil) else {
                throw ValidationError("Cannot write \(partial.path).")
            }
            let file = try FileHandle(forWritingTo: partial)
            var size = 0
            do {
                _ = try await service.readFile(guest.path, in: machine.id) { data in
                    try file.write(contentsOf: data)
                    size += data.count
                }
                try file.close()
                _ = try FileManager.default.replaceItemAt(target, withItemAt: partial)
            } catch {
                try? file.close()
                try? FileManager.default.removeItem(at: partial)
                throw error
            }
            print("Copied \(size) bytes from \(machine.name):\(guest.path) to \(target.path).")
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

func printError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}
