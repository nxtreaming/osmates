import ArgumentParser
import Darwin
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import Synchronization

struct MatrixCommand: AsyncParsableCommand, JSONCommand, CommandExitStatuses {
    static let exitStatuses: [ExitStatus] = [.checkFailed]

    static let configuration = CommandConfiguration(
        commandName: "matrix",
        abstract: "Run one script in a throwaway clone of each of several machines, with a JUnit report.",
        discussion: """
            Each machine or template gets a clone, which runs the script for its system as `osmates run` runs a \
            program. The clone is deleted whatever happens. A machine that fails stops none of the others. Needs \
            OSMates Pro.

            As many clones run at once as fit in the Mac's free memory, keeping 4 GiB for the Mac, with two macOS \
            machines at most. The first clone starts whatever its size.

            Exits 0 when every script exited 0 and every clone was deleted, 1 otherwise, and 130 after Control-C.

            Reports and artifacts: https://osmates.com/docs/matrix

            Examples:
            $ osmates matrix win11 ubuntu --script test.ps1 --script test.sh
            $ osmates matrix dev --script ci.sh --copy-in ./src --copy-out /tmp/out.log
            """)

    @Argument(help: "The machines or templates to clone, each once.")
    var machines: [String] = []

    @Option(
        help: ArgumentHelp(
            "A script to copy into each clone and run there; one for Windows and one for Linux and macOS at most.",
            discussion: """
                A .ps1, .cmd or .bat script runs on Windows, any other on Linux and macOS with /bin/sh. It's copied \
                to /tmp/ or C:\\Users\\Public\\ and runs there.
                """,
            valueName: "file"))
    var script: [String] = []

    @Option(
        name: .customLong("copy-in"),
        help: ArgumentHelp(
            "Copy a local file or folder into each clone first, to the guest path or beside the script.",
            valueName: "local[:guest]"))
    var copiesIn: [String] = []

    @Option(
        name: .customLong("copy-out"),
        help: ArgumentHelp(
            "Copy a file or folder out of each clone afterwards, into its machine's artifacts folder; a relative "
                + "path is beside the script.",
            valueName: "guest"))
    var copiesOut: [String] = []

    @Option(
        help: ArgumentHelp(
            "A new or empty folder for the report and each machine's files. Default: ./matrix-<date>-<time>.",
            discussion: """
                It gets junit.xml, with a testsuite for each machine and a testcase for each step with the script's \
                output. Each machine gets a folder with stdout.txt, stderr.txt and the --copy-out files in artifacts.
                """,
            valueName: "folder"))
    var to: String?

    @Option(help: "Run at most this many clones at once.")
    var parallel: Int?

    @OptionGroup var program: ProgramOptions

    @OptionGroup var output: OutputOptions<MatrixResult>

    func validate() throws {
        guard !machines.isEmpty else { throw ValidationError("Name a machine or template to run in.") }
        let names = Set(machines)
        guard names.count == machines.count else { throw ValidationError("Name each machine once.") }
        guard !script.isEmpty else { throw ValidationError("Give a --script to run.") }
        let kinds = script.map { MatrixScript(path: $0).systems }
        guard Set(kinds).count == kinds.count else {
            throw ValidationError("Give one --script for Windows and one for Linux and macOS at most.")
        }
        if let parallel, parallel < 1 { throw ValidationError("--parallel is 1 or more.") }
        guard copiesOut.allSatisfy({ !GuestFile.lastComponent(of: $0).isEmpty }) else {
            throw ValidationError("A --copy-out names a file or folder in the guest.")
        }
        _ = try copies()
        _ = try program.request([])
    }

    func copies() throws -> [MatrixCopy] {
        try copiesIn.map { text in
            let parts = text.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard !parts[0].isEmpty, parts.count == 1 || !parts[1].isEmpty else {
                throw ValidationError("\"\(text)\" is not local[:guest].")
            }
            return MatrixCopy(
                local: VirtualMachineCommand.Copy.absolute(String(parts[0])),
                guest: parts.count == 2 ? String(parts[1]) : nil)
        }
    }

    func run() async throws {
        let folder = try Self.folder(to)
        let request = MatrixRequest(
            machines: machines, process: try program.request([]),
            scripts: script.map {
                MatrixScript(path: VirtualMachineCommand.Copy.absolute($0))
            }, copiesIn: try copies(), copiesOut: copiesOut, folder: folder, parallel: parallel)
        let service = makeService()
        let matrix = TestMatrix(machines: service, jobs: service, editions: service)
        let plan = try await matrix.plan(request)
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let files = OutputFiles(folder: folder)
        for entry in plan.entries {
            try FileManager.default.createDirectory(
                atPath: MatrixPaths.artifacts(of: entry.machine, in: folder), withIntermediateDirectories: true)
            for stream in GuestOutputStream.allCases {
                let path = MatrixPaths.output(stream, of: entry.machine, in: folder)
                guard FileManager.default.createFile(atPath: path, contents: nil) else {
                    throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: path])
                }
            }
        }
        let task = Task {
            await matrix.run(
                plan, events: { printError(Self.line($0)) },
                output: { machine, stream, data in try files.append(data, to: stream, of: machine) })
        }
        let signals = onFirstSignal(of: [SIGINT, SIGTERM]) { _ in
            printError("Cancelling the matrix; each clone is deleted before it ends.")
            task.cancel()
        }
        let run = await task.value
        for source in signals {
            source.cancel()
        }
        files.close()
        try run.junit.xml().write(to: URL(filePath: run.result.report), options: .atomic)
        if output.json {
            try output.printJSON(run.result)
        } else {
            for machine in run.result.machines {
                printNow(Self.summary(machine))
            }
            printNow("Report: \(run.result.report)")
        }
        switch run.result.outcome {
        case .passed:
            return
        case .cancelled where task.isCancelled:
            throw CommandLineFailure.interrupted(
                Explanation(problem: "Control-C cancelled the matrix."))
        case .failed, .error, .cancelled:
            let failed = run.result.machines.filter { $0.outcome != .passed }.map(\.machine)
            throw CommandLineFailure.checkFailed(
                Explanation(
                    problem: "\(failed.count) of \(run.result.machines.count) machines did not pass: "
                        + failed.joined(separator: ", ") + ".",
                    suggestion: "See \(run.result.report) and each machine's folder."))
        }
    }

    // A new or empty folder, without a link on its way, which the command makes once the plan is made.
    static func folder(_ named: String?) throws -> String {
        let stamp = Date.now.formatted(.iso8601).replacing(":", with: "").replacing("T", with: "-").replacing(
            "Z", with: "")
        let name = named ?? "matrix-" + stamp
        let path = VirtualMachineCommand.Copy.absolute(name)
        var isFolder: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) {
            guard isFolder.boolValue, (try FileManager.default.contentsOfDirectory(atPath: path)).isEmpty else {
                throw ValidationError("\(path) is not a new or empty folder.")
            }
        }
        return path
    }

    static func line(_ event: TestMatrix.Event) -> String {
        switch event {
        case .started(let machine, let job): "\(machine): started as \(job)."
        case .step(let machine, let step): "\(machine): \(step.title)."
        case .cancelling(let machine): "\(machine): cancelling."
        case .ended(let result): summary(result)
        }
    }

    static func summary(_ machine: MatrixMachineResult) -> String {
        let seconds = machine.elapsed.wholeSeconds
        var line = "\(machine.machine): \(machine.outcome.rawValue) in \(seconds) s"
        if let problem = machine.steps.first(where: { $0.outcome == .failed || $0.outcome == .error })?.problem {
            line += ": " + (problem.split(separator: "\n").first.map(String.init) ?? problem)
        } else {
            line += "."
        }
        return line
    }

    // Each machine's streams, appended as they are read.
    final class OutputFiles: Sendable {
        private let folder: String
        private let handles = Mutex<[String: FileHandle]>([:])

        init(folder: String) {
            self.folder = folder
        }

        func append(_ data: Data, to stream: GuestOutputStream, of machine: String) throws {
            let path = MatrixPaths.output(stream, of: machine, in: folder)
            try handles.withLock { handles in
                if handles[path] == nil {
                    let handle = try FileHandle(forWritingTo: URL(filePath: path))
                    try handle.seekToEnd()
                    handles[path] = handle
                }
                try handles[path]?.write(contentsOf: data)
            }
        }

        func close() {
            handles.withLock { handles in
                for handle in handles.values {
                    try? handle.close()
                }
                handles = [:]
            }
        }
    }
}
